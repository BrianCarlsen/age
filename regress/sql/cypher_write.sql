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
-- A clause that writes is finished before the next clause starts: it writes for
-- all of its rows, and the next clause sees all of it. That must not depend on
-- the plan.
--
LOAD 'age';
SET search_path TO ag_catalog;
SET client_min_messages = warning;

-- Run a query on a new graph with each join method. Shows its rows, and the
-- vertices and the number of edges afterwards.
CREATE FUNCTION write_test(query text)
RETURNS TABLE (plans text, result text, vertices text, edges bigint)
LANGUAGE plpgsql AS $f$
DECLARE
    method text;
    methods text[] := ARRAY['nestloop', 'hashjoin', 'mergejoin'];
BEGIN
    CREATE TEMP TABLE outcome (plan text, result text, vertices text, edges bigint);
    FOREACH method IN ARRAY methods || 'any'::text LOOP
        PERFORM create_graph('write_test');
        PERFORM * FROM cypher('write_test', $$
            UNWIND range(1, 3) AS i CREATE (:N {i: i, c: 0}) $$) AS (a agtype);
        PERFORM set_config('enable_' || m, (method IN (m, 'any'))::text, true)
        FROM unnest(methods) m;
        EXECUTE format('INSERT INTO outcome (plan, result)
            SELECT %L, coalesce(string_agg(r::text, '' '' ORDER BY r::text COLLATE "C"), ''-'')
            FROM cypher(''write_test'', $c$ %s $c$) AS (r agtype)', method, query);
        PERFORM set_config('enable_' || m, 'true', true) FROM unnest(methods) m;
        EXECUTE 'UPDATE outcome SET
            vertices = (SELECT string_agg(v, '' '' ORDER BY v COLLATE "C")
                        FROM (SELECT l || p || ''x'' || count(*) AS v
                              FROM cypher(''write_test'', $c$ MATCH (n) RETURN label(n), properties(n) $c$) AS (l text, p text)
                              GROUP BY l, p) x),
            edges = (SELECT count(*) FROM write_test._ag_label_edge)
            WHERE plan = $1' USING method;
        PERFORM drop_graph('write_test', true);
    END LOOP;
    RETURN QUERY SELECT string_agg(o.plan, ' ' ORDER BY o.plan COLLATE "C"), o.result, o.vertices, o.edges
                 FROM outcome o GROUP BY 2, 3, 4 ORDER BY 1;
    DROP TABLE outcome;
END $f$;

\pset format unaligned
\pset tuples_only on
-- the next clause sees everything
SELECT * FROM write_test('MATCH (n:N) CREATE (n)-[:NEW]->(:X {i: n.i}) WITH n MATCH (n)-[:NEW]->(y) RETURN y.i');
SELECT * FROM write_test('MATCH (n:N) CREATE (n)-[:NEW]->(:X {i: n.i}) WITH n MATCH (n)-[:NEW*1..2]->(y) RETURN n.i');
SELECT * FROM write_test('MATCH (n:N) CREATE (n)-[:NEW]->(:X {i: n.i}) WITH n OPTIONAL MATCH (n)-[:NEW]->(y) RETURN [n.i, y.i]');
SELECT * FROM write_test('MATCH (n:N) CREATE (n)-[:NEW]->(:X {i: n.i}) WITH n WHERE EXISTS((n)-[:NEW]->()) RETURN n.i');
SELECT * FROM write_test('MATCH (n:N) CREATE (n)-[:NEW]->(:X) WITH n MATCH (n)-[:NEW]->(y) CREATE (y)-[:NEW]->(:X) WITH n MATCH (n)-[:NEW]->()-[:NEW]->(z) RETURN n.i');
SELECT * FROM write_test('MATCH (n:N) SET n.c = 1 WITH n MATCH (m:N) WHERE m.c = 1 RETURN [n.i, m.i]');
SELECT * FROM write_test('MATCH (n:N) DELETE n WITH n MATCH (m:N) RETURN m.i');
SELECT * FROM write_test('MATCH (n:N) MERGE (x:X {i: n.i}) WITH n MATCH (y:X) WHERE y.i = n.i RETURN y.i');
-- a later clause doesn't reduce what is written
SELECT * FROM write_test('MATCH (n:N) CREATE (:X {i: n.i}) WITH n WHERE n.i = 1 RETURN n.i');
SELECT * FROM write_test('MATCH (n:N) CREATE (:X {i: n.i}) WITH n WHERE false RETURN n.i');
SELECT * FROM write_test('MATCH (n:N) CREATE (:X {i: n.i}) RETURN n.i ORDER BY n.i LIMIT 1');
SELECT * FROM write_test('MATCH (n:N) CREATE (:X {i: n.i}) RETURN n.i LIMIT 0');
SELECT * FROM write_test('MATCH (n:N) CREATE (:X {i: n.i}) WITH n MATCH (n)-[:NOPE]->(y) RETURN n.i');
SELECT * FROM write_test('MATCH (n:N) CREATE (:X {i: n.i}) WITH n MATCH (y:N) WHERE y.i = 99 RETURN n.i');
SELECT * FROM write_test('MATCH (n:N) SET n.c = 1 WITH n WHERE n.i = 1 RETURN n.i');
SELECT * FROM write_test('MATCH (n:N) SET n.c = 1 RETURN 1 LIMIT 1');
SELECT * FROM write_test('MATCH (n:N) REMOVE n.c RETURN 1 LIMIT 1');
SELECT * FROM write_test('MATCH (n:N) WHERE n.i > 1 DELETE n RETURN 1 LIMIT 1');
SELECT * FROM write_test('MATCH (n:N) MERGE (x:X {i: n.i}) WITH n WHERE n.i = 1 RETURN n.i');
-- but nothing is written for rows that never reached the clause
SELECT * FROM write_test('MATCH (n:N) WHERE false CREATE (:X) RETURN n');
SELECT * FROM write_test('MATCH (n:N) WITH n LIMIT 1 CREATE (:X) RETURN 1');
-- a clause doesn't see its own writes
SELECT * FROM write_test('MATCH (n:N) CREATE (:N {i: n.i + 3, c: 0})');
SELECT * FROM write_test('MATCH (n:N) SET n.i = n.i + 1');
-- an update keeps earlier updates of the same entity
SELECT * FROM write_test('MATCH (n:N) MATCH (m:N) WHERE m.i = n.i SET n.c = 7 SET m.d = 1 RETURN [n, m] = [m, n]');
SELECT * FROM write_test('MATCH (n:N) MATCH (m:N) WHERE m.i = n.i SET n.c = 7, m.d = 1');
SELECT * FROM write_test('MATCH (n:N {i: 1}) UNWIND [1, 2, 3] AS v SET n.v = v SET n.w = v * 10');
SELECT * FROM write_test('UNWIND [1, 1, 2, 1] AS k MERGE (m:M {k: k}) ON CREATE SET m.n = 1 ON MATCH SET m.n = m.n + 1');
SELECT * FROM write_test('MERGE (n:N) ON MATCH SET n.x = 1');
-- DETACH DELETE takes the edges with it at once, DELETE leaves them to later clauses
SELECT * FROM write_test('MATCH (n:N) CREATE (n)-[:E]->(:X) WITH n DETACH DELETE n WITH 1 AS o MATCH ()-[e:E]->() RETURN e');
SELECT * FROM write_test('MATCH (n:N) CREATE (n)-[e:E]->(:X) WITH n, e DELETE n WITH e DELETE e');
SELECT * FROM write_test('MATCH (n:N) CREATE (n)-[e:E]->(:X) WITH n DELETE n');
\pset format aligned
\pset tuples_only off

-- a parameter that makes the condition false
SELECT create_graph('cypher_write');
CREATE FUNCTION write_count() RETURNS bigint LANGUAGE sql
AS 'SELECT count(*) FROM cypher_write._ag_label_vertex';
PREPARE write_flag(agtype) AS SELECT * FROM cypher('cypher_write', $$
    UNWIND [1, 2] AS i CREATE (:X {i: i}) WITH i WHERE $flag RETURN i $$, $1) AS (i agtype);
EXECUTE write_flag('{"flag": false}');
EXECUTE write_flag('{"flag": true}');
SELECT write_count();
-- SQL around the query that doesn't want its rows
SELECT * FROM cypher('cypher_write', $$ CREATE (:X) $$) AS (a agtype) WHERE false;
SELECT * FROM cypher('cypher_write', $$ CREATE (:X) $$) AS (a agtype) LIMIT 0;
SELECT write_count();
-- a write that can't be executed is an error
WITH unused AS (SELECT * FROM cypher('cypher_write', $$ CREATE (:X) $$) AS (a agtype)) SELECT 1;
SELECT write_count();
-- cursors
BEGIN;
DECLARE c SCROLL CURSOR WITH HOLD FOR SELECT * FROM cypher('cypher_write', $$
    UNWIND [1, 2, 3] AS i CREATE (:X {i: i}) RETURN i $$) AS (i agtype);
SELECT write_count();
FETCH 1 FROM c;
SELECT write_count();
COMMIT;
FETCH ALL FROM c;
FETCH FIRST FROM c;
CLOSE c;
SELECT write_count();
-- EXPLAIN writes nothing, EXPLAIN ANALYZE does
EXPLAIN (COSTS OFF) SELECT * FROM cypher('cypher_write', $$
    UNWIND [1, 2] AS i CREATE (:X {i: i}) WITH i WHERE i = 1 RETURN i $$) AS (i agtype);
SELECT write_count();
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF, BUFFERS OFF) SELECT * FROM cypher('cypher_write', $$
    UNWIND [1, 2] AS i CREATE (:X {i: i}) WITH i WHERE i = 1 RETURN i $$) AS (i agtype);
SELECT write_count();

DROP FUNCTION write_count;
DROP FUNCTION write_test;
SELECT drop_graph('cypher_write', true);
