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

--* This is a TEMPLATE for upgrading from the previous version of Apache AGE
--* Please adjust the below ALTER EXTENSION to reflect the -- correct version it
--* is upgrading to.

-- This will only work within a major version of PostgreSQL, not across
-- major versions.

-- complain if script is sourced in psql, rather than via CREATE EXTENSION
\echo Use "ALTER EXTENSION age UPDATE TO '1.X.0'" to load this file. \quit

--* Please add all additions, deletions, and modifications to the end of this
--* file. We need to keep the order of these changes.
--* REMOVE ALL LINES ABOVE, and this one, that start with --*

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

-- correct databases that were restored by an older version
SELECT ag_catalog.age_repair_graph_references();
