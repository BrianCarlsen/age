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

--
-- A graph is identified by the OID of its schema, which changes when a dump is
-- restored. The graph must be usable right after the restore.
--
LOAD 'age';
SET search_path TO ag_catalog;
\set VERBOSITY terse

SELECT create_graph('restore_a');
SELECT create_graph('restore_b');
SELECT * FROM cypher('restore_a', $$
    CREATE (:Pump {n: 1})-[:FEEDS]->(:Valve {n: 2})
$$) AS (a agtype);
SELECT * FROM cypher('restore_b', $$
    CREATE (:Customer {n: 1})-[:PAYS]->(:Invoice {n: 2})
$$) AS (a agtype);

--
-- dump and restore into another database
--
\set regress_db :DBNAME
CREATE DATABASE graph_restore_copy;
\setenv PGDATABASE :DBNAME
\! "$AGE_PG_BINDIR/pg_dump" -Fc -n ag_catalog -n restore_a -n restore_b -e age | "$AGE_PG_BINDIR/pg_restore" --exit-on-error -d graph_restore_copy

\c graph_restore_copy
LOAD 'age';
SET search_path TO ag_catalog;
\set VERBOSITY terse

SELECT name, graphid = namespace::oid AS right_schema,
       (SELECT count(*) FROM ag_label WHERE graph = graphid) AS labels
FROM ag_graph ORDER BY name;
SELECT * FROM cypher('restore_a', $$ MATCH (x) RETURN x ORDER BY id(x) $$) AS (x agtype);
SELECT * FROM cypher('restore_a', $$ MATCH p = (:Pump)-[*1..2]->() RETURN p $$) AS (p agtype);
SELECT * FROM cypher('restore_a', $$ MATCH (x:Pump) SET x.s = 1 RETURN x.s $$) AS (x agtype);
SELECT * FROM cypher('restore_a', $$
    MATCH (x:Pump), (y:Valve) CREATE (y)-[e:RETURNS]->(x) RETURN e
$$) AS (e agtype);
SELECT * FROM cypher('restore_a', $$ MERGE (x:Tank {n: 3}) RETURN x $$) AS (x agtype);
SELECT * FROM cypher('restore_b', $$ MATCH (x) DETACH DELETE x $$) AS (x agtype);
SELECT drop_graph('restore_b', true);

\c :regress_db
LOAD 'age';
SET search_path TO ag_catalog;
\set VERBOSITY terse
DROP DATABASE graph_restore_copy;

--
-- The old number can belong to another graph now. Load the rows as a restore
-- does, with the numbers of the two graphs exchanged.
--
CREATE TEMP TABLE saved_graph AS SELECT * FROM ag_graph WHERE name LIKE 'restore_%';
CREATE TEMP TABLE saved_label AS SELECT * FROM ag_label WHERE graph IN (SELECT graphid FROM saved_graph);
CREATE TEMP TABLE exchanged AS
    SELECT a.graphid AS old_oid, b.graphid AS new_oid
    FROM saved_graph a JOIN saved_graph b ON a.name <> b.name;

DELETE FROM ag_label WHERE graph IN (SELECT graphid FROM saved_graph);
DELETE FROM ag_graph WHERE graphid IN (SELECT graphid FROM saved_graph);
INSERT INTO ag_graph
    SELECT new_oid, name, namespace FROM saved_graph JOIN exchanged ON old_oid = graphid;
INSERT INTO ag_label
    SELECT name, new_oid, id, kind, relation, seq_name FROM saved_label JOIN exchanged ON old_oid = graph;

(TABLE ag_graph EXCEPT TABLE saved_graph) UNION ALL (TABLE saved_graph EXCEPT TABLE ag_graph);
(SELECT * FROM ag_label WHERE graph IN (SELECT graphid FROM saved_graph) EXCEPT TABLE saved_label)
UNION ALL (TABLE saved_label EXCEPT TABLE ag_label);
SELECT * FROM cypher('restore_a', $$ MATCH (x) RETURN x ORDER BY id(x) $$) AS (x agtype);

--
-- A restore without the triggers leaves the old numbers. The graph must not be
-- used then, and can be repaired.
--
SELECT age_repair_graph_references();

ALTER TABLE ag_graph DISABLE TRIGGER age_set_graph_reference;
ALTER TABLE ag_label DISABLE TRIGGER age_set_graph_reference;
DELETE FROM ag_label WHERE graph IN (SELECT graphid FROM saved_graph);
DELETE FROM ag_graph WHERE graphid IN (SELECT graphid FROM saved_graph);
INSERT INTO ag_graph
    SELECT new_oid, name, namespace FROM saved_graph JOIN exchanged ON old_oid = graphid;
INSERT INTO ag_label
    SELECT name, new_oid, id, kind, relation, seq_name FROM saved_label JOIN exchanged ON old_oid = graph;
ALTER TABLE ag_graph ENABLE ALWAYS TRIGGER age_set_graph_reference;
ALTER TABLE ag_label ENABLE ALWAYS TRIGGER age_set_graph_reference;

-- a new session, without anything in its caches
\c :regress_db
LOAD 'age';
SET search_path TO ag_catalog;
\set VERBOSITY terse

SELECT * FROM cypher('restore_a', $$ MATCH (x) RETURN x $$) AS (x agtype);
SELECT * FROM cypher('restore_a', $$ MATCH (x) RETURN x $$) AS (x agtype);
SELECT * FROM cypher('restore_b', $$ CREATE (:Customer) $$) AS (x agtype);
SELECT create_vlabel('restore_b', 'New');
SELECT drop_graph('restore_a', true);

-- writes to a label's table are possible, a restore needs them
INSERT INTO restore_a."Pump" (id, properties)
    SELECT id, '{"n": 4}' FROM (SELECT _graphid(3, 100) AS id) x;

SELECT age_repair_graph_references();
SELECT age_repair_graph_references();
SELECT count(*) AS wrong FROM ag_graph WHERE graphid <> namespace::oid;
SELECT count(*) AS wrong FROM ag_label l JOIN pg_class c ON c.oid = l.relation WHERE c.relnamespace <> l.graph;
SELECT * FROM cypher('restore_a', $$ MATCH (x) RETURN x ORDER BY id(x) $$) AS (x agtype);
SELECT * FROM cypher('restore_a', $$ MATCH p = (:Pump)-[*1..2]->() RETURN p $$) AS (p agtype);
-- a change of the table is still noticed by a loaded graph
DELETE FROM restore_a."FEEDS";
SELECT * FROM cypher('restore_a', $$ MATCH p = (:Pump)-[*1..2]->() RETURN p $$) AS (p agtype);
SELECT * FROM cypher('restore_b', $$ CREATE (x:Customer {n: 5}) RETURN x $$) AS (x agtype);

-- only for the owner of the extension
CREATE ROLE graph_restore_user;
GRANT USAGE ON SCHEMA ag_catalog TO graph_restore_user;
SET ROLE graph_restore_user;
SELECT age_repair_graph_references();
RESET ROLE;
REVOKE USAGE ON SCHEMA ag_catalog FROM graph_restore_user;
DROP ROLE graph_restore_user;

-- between age_prepare_pg_upgrade() and age_finish_pg_upgrade()
SET client_min_messages TO warning;
SELECT age_prepare_pg_upgrade();
\c :regress_db
LOAD 'age';
SET search_path TO ag_catalog;
SET client_min_messages TO warning;
\set VERBOSITY terse
SELECT count(*) FROM cypher('restore_a', $$ MATCH (x) RETURN x $$) AS (x agtype);
SELECT age_repair_graph_references();
-- pg_upgrade gives the schemas new OIDs, the old one can be in use by another
\c :regress_db
LOAD 'age';
SET search_path TO ag_catalog;
SET client_min_messages TO warning;
\set VERBOSITY terse
BEGIN;
ALTER TABLE ag_label DROP CONSTRAINT fk_graph_oid;
UPDATE ag_graph SET graphid = 11, namespace = 11 WHERE name = 'restore_a';
SELECT * FROM cypher('restore_a', $$ MATCH (x) RETURN x $$) AS (x agtype);
ROLLBACK;
SELECT age_finish_pg_upgrade();
RESET client_min_messages;
SELECT count(*) FROM cypher('restore_a', $$ MATCH (x) RETURN x $$) AS (x agtype);

--
-- The default of a label's id contains the name of the graph. It has to follow
-- when the graph is renamed.
--
SELECT create_graph('plant');
SELECT * FROM cypher('plant', $$
    CREATE (:Pump {n: 1})-[:FEEDS]->(:Valve {n: 2})
$$) AS (a agtype);
SELECT alter_graph('plant', 'RENAME', 'plant_old');
SELECT * FROM cypher('plant_old', $$
    CREATE (x:Pump {n: 3})-[e:FEEDS]->(y:Valve {n: 4}) RETURN x, e, y
$$) AS (x agtype, e agtype, y agtype);
SELECT * FROM cypher('plant_old', $$ MERGE (x {n: 5}) RETURN x $$) AS (x agtype);
SELECT * FROM cypher('plant_old', $$ CREATE (x:Tank {n: 6}) RETURN x $$) AS (x agtype);
INSERT INTO plant_old."Pump" (properties) VALUES ('{"n": 7}') RETURNING id;

-- Another graph with the old name has other ids for the same labels.
SELECT create_graph('plant');
SELECT * FROM cypher('plant', $$ CREATE (:Valve {n: 1}) $$) AS (a agtype);
SELECT * FROM cypher('plant', $$ CREATE (:Pump {n: 2}) $$) AS (a agtype);
SELECT * FROM cypher('plant_old', $$ CREATE (:Pump {n: 8}) $$) AS (a agtype);
SELECT * FROM cypher('plant_old', $$ MATCH (x) WHERE x.n = 8 RETURN x $$) AS (x agtype);

-- a rename that is rolled back
BEGIN;
SELECT alter_graph('plant_old', 'RENAME', 'plant_new');
SELECT * FROM cypher('plant_new', $$ CREATE (x:Pump {n: 9}) RETURN x $$) AS (x agtype);
ROLLBACK;
SELECT * FROM cypher('plant_old', $$ CREATE (x:Pump {n: 10}) RETURN x $$) AS (x agtype);

-- a graph that was renamed by an older version
ALTER TABLE ONLY plant_old."Pump" ALTER id SET DEFAULT
    _graphid(_label_id('plant', 'Pump')::integer, nextval('plant_old."Pump_id_seq"'));
SELECT * FROM cypher('plant_old', $$ CREATE (:Pump {n: 11}) $$) AS (a agtype);
SELECT age_repair_graph_references();
SELECT age_repair_graph_references();
SELECT * FROM cypher('plant_old', $$ CREATE (x:Pump {n: 12}) RETURN x $$) AS (x agtype);

SELECT drop_graph('plant', true);
SELECT drop_graph('plant_old', true);

SELECT drop_graph('restore_a', true);
SELECT drop_graph('restore_b', true);
