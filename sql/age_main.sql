/*
 * Licensed to the Apache Software Foundation (ASF) under one
 * or more contributor license agreements.  See the NOTICE file
 * distributed with this work for additional information
 * regarding copyright ownership.  The ASF licenses this file
 * to you under the Apache License, Version 2.0 (the
 * "License"); you may not use this file except in compliance
 * with the License.  You may obtain a copy of the License at
 *
 * http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing,
 * software distributed under the License is distributed on an
 * "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
 * KIND, either express or implied.  See the License for the
 * specific language governing permissions and limitations
 * under the License.
 */

-- complain if script is sourced in psql, rather than via CREATE EXTENSION
\echo Use "CREATE EXTENSION age" to load this file. \quit

--
-- Ensure ag_catalog is created and owned by the installing role.
--
-- CREATE EXTENSION places all of AGE's objects in ag_catalog. A normal install
-- creates that schema, owned by the installer. If ag_catalog already exists and
-- is owned by a different role, that role would retain control over the schema
-- that holds AGE's catalog objects. To keep ownership well-defined, refuse to
-- install into a pre-existing ag_catalog owned by another role. Ownership is
-- compared directly (not via role membership) so the check is exact even for a
-- superuser, who is otherwise considered a member of every role.
--
DO $age_install_guard$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM pg_catalog.pg_namespace n
        WHERE n.nspname = 'ag_catalog'
          AND n.nspowner <> (SELECT r.oid
                             FROM pg_catalog.pg_roles r
                             WHERE r.rolname = current_user)
    ) THEN
        RAISE EXCEPTION 'schema "ag_catalog" already exists and is not owned by the installing role "%"', current_user
            USING HINT = 'Apache AGE will not install into a pre-existing ag_catalog owned by another role. Drop it (DROP SCHEMA ag_catalog CASCADE) or transfer its ownership to the installing role, then retry CREATE EXTENSION age.';
    END IF;
END
$age_install_guard$;

--
-- catalog tables
--

CREATE TABLE ag_graph (
                          graphid oid NOT NULL,
                          name name NOT NULL,
                          namespace regnamespace NOT NULL
);

CREATE UNIQUE INDEX ag_graph_graphid_index ON ag_graph USING btree (graphid);

-- include content of the ag_graph table into the pg_dump output
SELECT pg_catalog.pg_extension_config_dump('ag_graph', '');

CREATE UNIQUE INDEX ag_graph_name_index ON ag_graph USING btree (name);

CREATE UNIQUE INDEX ag_graph_namespace_index
    ON ag_graph
    USING btree (namespace);

-- 0 is an invalid label ID
CREATE DOMAIN label_id AS int NOT NULL CHECK (VALUE > 0 AND VALUE <= 65535);

CREATE DOMAIN label_kind AS "char" NOT NULL CHECK (VALUE = 'v' OR VALUE = 'e');

CREATE TABLE ag_label (
                          name name NOT NULL,
                          graph oid NOT NULL,
                          id label_id,
                          kind label_kind,
                          relation regclass NOT NULL,
                          seq_name name NOT NULL,
                          CONSTRAINT fk_graph_oid
                              FOREIGN KEY(graph)
                                  REFERENCES ag_graph(graphid)
);

-- include content of the ag_label table into the pg_dump output
SELECT pg_catalog.pg_extension_config_dump('ag_label', '');

CREATE UNIQUE INDEX ag_label_name_graph_index
    ON ag_label
    USING btree (name, graph);

CREATE UNIQUE INDEX ag_label_graph_oid_index
    ON ag_label
    USING btree (graph, id);

CREATE UNIQUE INDEX ag_label_relation_index ON ag_label USING btree (relation);

CREATE UNIQUE INDEX ag_label_seq_name_graph_index
    ON ag_label
    USING btree (seq_name, graph);

--
-- A graph is identified by the OID of its schema. A dump contains that OID as a
-- number, but the schema gets another one when the dump is restored. The columns
-- "namespace" and "relation" are dumped as names, so the rows that a restore
-- loads get the current OID from there. AGE itself inserts its rows without
-- triggers, they are always right.
--
CREATE FUNCTION ag_catalog.age_set_graph_reference()
    RETURNS trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog, ag_catalog
    AS $function$
BEGIN
    IF TG_TABLE_NAME = 'ag_graph' THEN
        NEW.graphid := NEW.namespace::oid;
    ELSE
        SELECT relnamespace INTO STRICT NEW.graph
        FROM pg_catalog.pg_class
        WHERE oid = NEW.relation;
    END IF;

    RETURN NEW;
END;
$function$;

CREATE TRIGGER age_set_graph_reference
    BEFORE INSERT ON ag_catalog.ag_graph
    FOR EACH ROW EXECUTE FUNCTION ag_catalog.age_set_graph_reference();
ALTER TABLE ag_catalog.ag_graph
    ENABLE ALWAYS TRIGGER age_set_graph_reference;

CREATE TRIGGER age_set_graph_reference
    BEFORE INSERT ON ag_catalog.ag_label
    FOR EACH ROW EXECUTE FUNCTION ag_catalog.age_set_graph_reference();
ALTER TABLE ag_catalog.ag_label
    ENABLE ALWAYS TRIGGER age_set_graph_reference;

--
-- age_repair_graph_references()
--
-- Corrects ag_graph.graphid and ag_label.graph if they are not the OID of the
-- graph's schema. The triggers above take care of this during a restore; the
-- function is for databases that were restored without them, by an older version
-- or with pg_restore --disable-triggers. It does no harm to run it again.
--
-- It also corrects the name of the graph in the defaults of its labels, which was
-- not done when older versions renamed a graph.
--
CREATE FUNCTION ag_catalog._invalidate_label_caches()
    RETURNS void
    LANGUAGE c
    AS 'MODULE_PATHNAME';

REVOKE ALL ON FUNCTION ag_catalog._invalidate_label_caches() FROM PUBLIC;

CREATE FUNCTION ag_catalog._set_label_default_graph_name(label_relation regclass,
                                                         graph_name name)
    RETURNS boolean
    LANGUAGE c
    STRICT
    AS 'MODULE_PATHNAME';

REVOKE ALL ON FUNCTION
    ag_catalog._set_label_default_graph_name(regclass, name) FROM PUBLIC;

CREATE FUNCTION ag_catalog.age_repair_graph_references()
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = pg_catalog, ag_catalog
    AS $function$
DECLARE
    graphs ag_catalog.ag_graph[];
    labels ag_catalog.ag_label[];
    wrong_graphs integer;
    wrong_defaults integer := 0;
    wrong_ids bigint;
    label record;
BEGIN
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_attribute
               WHERE attrelid = 'ag_catalog.ag_graph'::regclass
                 AND attname = 'namespace'
                 AND atttypid = 'pg_catalog.oid'::regtype) THEN
        RAISE EXCEPTION 'the database is prepared for pg_upgrade'
            USING HINT = 'Run age_finish_pg_upgrade() after pg_upgrade, or age_revert_pg_upgrade_changes() to cancel it.';
    END IF;

    LOCK TABLE ag_catalog.ag_graph, ag_catalog.ag_label
        IN SHARE ROW EXCLUSIVE MODE;

    SELECT count(*) INTO wrong_graphs
    FROM ag_catalog.ag_graph
    WHERE graphid <> namespace::oid;

    IF wrong_graphs > 0 THEN
        -- The rows are written again instead of updated: the wrong number of one
        -- graph can be the right number of another one, and the columns are
        -- unique.
        SELECT array_agg(g) INTO graphs FROM ag_catalog.ag_graph g;
        SELECT array_agg(l) INTO labels FROM ag_catalog.ag_label l;

        DELETE FROM ag_catalog.ag_label;
        DELETE FROM ag_catalog.ag_graph;

        INSERT INTO ag_catalog.ag_graph (graphid, name, namespace)
        SELECT g.namespace::oid, g.name, g.namespace
        FROM unnest(graphs) g;

        INSERT INTO ag_catalog.ag_label
            (name, graph, id, kind, relation, seq_name)
        SELECT l.name, g.namespace::oid, l.id, l.kind, l.relation, l.seq_name
        FROM unnest(labels) l
        JOIN unnest(graphs) g ON g.graphid = l.graph;

        IF (SELECT count(*) FROM ag_catalog.ag_label) <>
           coalesce(cardinality(labels), 0) THEN
            RAISE EXCEPTION 'ag_label has labels that belong to no graph';
        END IF;

        PERFORM ag_catalog._invalidate_label_caches();
    END IF;

    FOR label IN
        SELECT l.relation, l.id, g.name AS graph_name
        FROM ag_catalog.ag_label l
        JOIN ag_catalog.ag_graph g ON g.graphid = l.graph
        WHERE EXISTS (SELECT 1 FROM pg_catalog.pg_class c
                      WHERE c.oid = l.relation)
        ORDER BY l.graph, l.id
    LOOP
        CONTINUE WHEN NOT ag_catalog._set_label_default_graph_name(
            label.relation, label.graph_name);

        wrong_defaults := wrong_defaults + 1;

        -- If another graph got the old name, its labels were used for new ids.
        EXECUTE format('SELECT count(*) FROM ONLY %s '
                       'WHERE ag_catalog._extract_label_id(id)::integer <> $1',
                       label.relation)
            INTO wrong_ids USING label.id::integer;

        IF wrong_ids > 0 THEN
            RAISE WARNING '% row(s) of % have the id of another label',
                wrong_ids, label.relation
                USING HINT = 'They were created after the graph was renamed and another graph got its old name. They are not changed, edges may refer to them.';
        END IF;
    END LOOP;

    RAISE NOTICE 'corrected the schema reference of % graph(s) and the graph name of % label(s)',
        wrong_graphs, wrong_defaults;
END;
$function$;

REVOKE ALL ON FUNCTION ag_catalog.age_repair_graph_references() FROM PUBLIC;

--
-- catalog lookup functions
--

CREATE FUNCTION ag_catalog._label_id(graph_name name, label_name name)
    RETURNS label_id
    LANGUAGE c
    STABLE
PARALLEL SAFE
AS 'MODULE_PATHNAME';

-- Internal selftest for the agehash open-addressing hashtable. Returns "OK"
-- on success or "FAIL: ..." with a diagnostic message. Intended for the
-- agehash regression test only.
CREATE FUNCTION ag_catalog._agehash_self_test()
    RETURNS text
    LANGUAGE c
    VOLATILE
    PARALLEL UNSAFE
AS 'MODULE_PATHNAME';

--
-- utility functions
--

CREATE FUNCTION ag_catalog.create_graph(graph_name name)
    RETURNS void
    LANGUAGE c
    AS 'MODULE_PATHNAME';

CREATE FUNCTION ag_catalog.drop_graph(graph_name name, cascade boolean = false)
    RETURNS void
    LANGUAGE c
    AS 'MODULE_PATHNAME';

CREATE FUNCTION ag_catalog.create_vlabel(graph_name cstring, label_name cstring)
    RETURNS void
    LANGUAGE c
    AS 'MODULE_PATHNAME';

CREATE FUNCTION ag_catalog.create_elabel(graph_name cstring, label_name cstring)
    RETURNS void
    LANGUAGE c
    AS 'MODULE_PATHNAME';

CREATE FUNCTION ag_catalog.alter_graph(graph_name name, operation cstring,
                                       new_value name)
    RETURNS void
    LANGUAGE c
    AS 'MODULE_PATHNAME';

CREATE FUNCTION ag_catalog.drop_label(graph_name name, label_name name,
                                      force boolean = false)
    RETURNS void
    LANGUAGE c
    AS 'MODULE_PATHNAME';

--
-- If `load_as_agtype` is true, property values are loaded as agtype; otherwise
-- loaded as string.
--
CREATE FUNCTION ag_catalog.load_labels_from_file(graph_name name,
                                                 label_name name,
                                                 file_path text,
                                                 id_field_exists bool default true,
                                                 load_as_agtype bool default false)
    RETURNS void
    LANGUAGE c
    AS 'MODULE_PATHNAME';

CREATE FUNCTION ag_catalog.load_edges_from_file(graph_name name,
                                                label_name name,
                                                file_path text,
                                                load_as_agtype bool default false)
    RETURNS void
    LANGUAGE c
    AS 'MODULE_PATHNAME';

--
-- graphid type
--

-- define graphid as a shell type first
CREATE TYPE graphid;

CREATE FUNCTION ag_catalog.graphid_in(cstring)
    RETURNS graphid
    LANGUAGE c
    IMMUTABLE
RETURNS NULL ON NULL INPUT
PARALLEL SAFE
AS 'MODULE_PATHNAME';

CREATE FUNCTION ag_catalog.graphid_out(graphid)
    RETURNS cstring
    LANGUAGE c
    IMMUTABLE
RETURNS NULL ON NULL INPUT
PARALLEL SAFE
AS 'MODULE_PATHNAME';

-- binary I/O functions
CREATE FUNCTION ag_catalog.graphid_send(graphid)
    RETURNS bytea
    LANGUAGE c
    IMMUTABLE
RETURNS NULL ON NULL INPUT
PARALLEL SAFE
AS 'MODULE_PATHNAME';

CREATE FUNCTION ag_catalog.graphid_recv(internal)
    RETURNS graphid
    LANGUAGE c
    IMMUTABLE
RETURNS NULL ON NULL INPUT
PARALLEL SAFE
AS 'MODULE_PATHNAME';

CREATE TYPE graphid (
  INPUT = ag_catalog.graphid_in,
  OUTPUT = ag_catalog.graphid_out,
  SEND = ag_catalog.graphid_send,
  RECEIVE = ag_catalog.graphid_recv,
  INTERNALLENGTH = 8,
  PASSEDBYVALUE,
  ALIGNMENT = float8,
  STORAGE = plain
);

--
-- graphid - comparison operators (=, <>, <, >, <=, >=)
--

CREATE FUNCTION ag_catalog.graphid_eq(graphid, graphid)
    RETURNS boolean
    LANGUAGE c
    IMMUTABLE
RETURNS NULL ON NULL INPUT
PARALLEL SAFE
AS 'MODULE_PATHNAME';

CREATE OPERATOR = (
  FUNCTION = ag_catalog.graphid_eq,
  LEFTARG = graphid,
  RIGHTARG = graphid,
  COMMUTATOR = =,
  NEGATOR = <>,
  RESTRICT = eqsel,
  JOIN = eqjoinsel,
  HASHES,
  MERGES
);

CREATE FUNCTION ag_catalog.graphid_ne(graphid, graphid)
    RETURNS boolean
    LANGUAGE c
    IMMUTABLE
RETURNS NULL ON NULL INPUT
PARALLEL SAFE
AS 'MODULE_PATHNAME';

CREATE OPERATOR <> (
  FUNCTION = ag_catalog.graphid_ne,
  LEFTARG = graphid,
  RIGHTARG = graphid,
  COMMUTATOR = <>,
  NEGATOR = =,
  RESTRICT = neqsel,
  JOIN = neqjoinsel
);

CREATE FUNCTION ag_catalog.graphid_lt(graphid, graphid)
    RETURNS boolean
    LANGUAGE c
    IMMUTABLE
RETURNS NULL ON NULL INPUT
PARALLEL SAFE
AS 'MODULE_PATHNAME';

CREATE OPERATOR < (
  FUNCTION = ag_catalog.graphid_lt,
  LEFTARG = graphid,
  RIGHTARG = graphid,
  COMMUTATOR = >,
  NEGATOR = >=,
  RESTRICT = scalarltsel,
  JOIN = scalarltjoinsel
);

CREATE FUNCTION ag_catalog.graphid_gt(graphid, graphid)
    RETURNS boolean
    LANGUAGE c
    IMMUTABLE
RETURNS NULL ON NULL INPUT
PARALLEL SAFE
AS 'MODULE_PATHNAME';

CREATE OPERATOR > (
  FUNCTION = ag_catalog.graphid_gt,
  LEFTARG = graphid,
  RIGHTARG = graphid,
  COMMUTATOR = <,
  NEGATOR = <=,
  RESTRICT = scalargtsel,
  JOIN = scalargtjoinsel
);

CREATE FUNCTION ag_catalog.graphid_le(graphid, graphid)
    RETURNS boolean
    LANGUAGE c
    IMMUTABLE
RETURNS NULL ON NULL INPUT
PARALLEL SAFE
AS 'MODULE_PATHNAME';

CREATE OPERATOR <= (
  FUNCTION = ag_catalog.graphid_le,
  LEFTARG = graphid,
  RIGHTARG = graphid,
  COMMUTATOR = >=,
  NEGATOR = >,
  RESTRICT = scalarlesel,
  JOIN = scalarlejoinsel
);

CREATE FUNCTION ag_catalog.graphid_ge(graphid, graphid)
    RETURNS boolean
    LANGUAGE c
    IMMUTABLE
RETURNS NULL ON NULL INPUT
PARALLEL SAFE
AS 'MODULE_PATHNAME';

CREATE OPERATOR >= (
  FUNCTION = ag_catalog.graphid_ge,
  LEFTARG = graphid,
  RIGHTARG = graphid,
  COMMUTATOR = <=,
  NEGATOR = <,
  RESTRICT = scalargesel,
  JOIN = scalargejoinsel
);

--
-- graphid - B-tree support functions
--

-- comparison support
CREATE FUNCTION ag_catalog.graphid_btree_cmp(graphid, graphid)
    RETURNS int
    LANGUAGE c
    IMMUTABLE
RETURNS NULL ON NULL INPUT
PARALLEL SAFE
AS 'MODULE_PATHNAME';

-- sort support
CREATE FUNCTION ag_catalog.graphid_btree_sort(internal)
    RETURNS void
    LANGUAGE c
    IMMUTABLE
RETURNS NULL ON NULL INPUT
PARALLEL SAFE
AS 'MODULE_PATHNAME';

--
-- define operator classes for graphid
--

-- B-tree strategies
--   1: less than
--   2: less than or equal
--   3: equal
--   4: greater than or equal
--   5: greater than
--
-- B-tree support functions
--   1: compare two keys and return an integer less than zero, zero, or greater
--      than zero, indicating whether the first key is less than, equal to, or
--      greater than the second
--   2: return the addresses of C-callable sort support function(s) (optional)
--   3: compare a test value to a base value plus/minus an offset, and return
--      true or false according to the comparison result (optional)
CREATE OPERATOR CLASS graphid_ops DEFAULT FOR TYPE graphid USING btree AS
  OPERATOR 1 <,
  OPERATOR 2 <=,
  OPERATOR 3 =,
  OPERATOR 4 >=,
  OPERATOR 5 >,
  FUNCTION 1 ag_catalog.graphid_btree_cmp (graphid, graphid),
  FUNCTION 2 ag_catalog.graphid_btree_sort (internal);

--
-- graphid functions
--

CREATE FUNCTION ag_catalog._graphid(label_id int, entry_id bigint)
    RETURNS graphid
    LANGUAGE c
    IMMUTABLE
PARALLEL SAFE
AS 'MODULE_PATHNAME';

CREATE FUNCTION ag_catalog._extract_label_id(graphid)
    RETURNS label_id
    LANGUAGE c
    STABLE
PARALLEL SAFE
AS 'MODULE_PATHNAME';

--
-- VLE cache invalidation trigger function.
-- Installed on graph label tables to catch SQL-level mutations
-- (INSERT/UPDATE/DELETE/TRUNCATE) and increment the graph's
-- version counter so VLE caches are properly invalidated.
--
CREATE FUNCTION ag_catalog.age_invalidate_graph_cache()
    RETURNS trigger
    LANGUAGE c
AS 'MODULE_PATHNAME';
