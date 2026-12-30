# A backend keeps a loaded graph for later queries. It must never show changes
# that aren't committed, miss changes that are, or show changes that were
# rolled back.
#
# The queries have no property maps, because } ends an SQL block here.

setup
{
    LOAD 'age';
    SET search_path = ag_catalog, public;
    SELECT count(create_graph('iso_cache'));
    SELECT * FROM cypher('iso_cache', $$ CREATE (a:N)-[:R]->(b:N)-[:R]->(c:N) SET a.i = 1, b.i = 2, c.i = 3 $$) AS (r agtype);
}

teardown
{
    LOAD 'age';
    SET search_path = ag_catalog, public;
    SELECT count(drop_graph('iso_cache', true));
}

session writer
setup           { LOAD 'age'; SET search_path = ag_catalog, public; }
step w_begin    { BEGIN; }
step w_create   { SELECT * FROM cypher('iso_cache', $$ MATCH (a:N) WHERE a.i = 3 CREATE (a)-[:R]->(b:N) SET b.i = 4 $$) AS (r agtype); }
step w_merge    { SELECT * FROM cypher('iso_cache', $$ MATCH (a:N) WHERE a.i = 3 MERGE (a)-[:R]->(b:N) SET b.i = 4 $$) AS (r agtype); }
step w_set      { SELECT * FROM cypher('iso_cache', $$ MATCH (a:N) WHERE a.i = 3 SET a.i = 30 $$) AS (r agtype); }
step w_delete   { SELECT * FROM cypher('iso_cache', $$ MATCH (a:N) WHERE a.i = 3 DETACH DELETE a $$) AS (r agtype); }
step w_replica  { SET session_replication_role = replica; INSERT INTO iso_cache."R" (start_id, end_id) SELECT end_id, start_id FROM iso_cache."R"; RESET session_replication_role; }
step w_disabled { ALTER TABLE iso_cache."R" DISABLE TRIGGER ALL; INSERT INTO iso_cache."R" (start_id, end_id) SELECT end_id, start_id FROM iso_cache."R"; }
step w_generate { SELECT count(create_complete_graph('iso_cache', 2, 'R', 'N')); }
step w_commit   { COMMIT; }
step w_rollback { ROLLBACK; }

session reader
setup           { LOAD 'age'; SET search_path = ag_catalog, public; }
step r_begin    { BEGIN ISOLATION LEVEL REPEATABLE READ; }
# without a known start vertex, this always uses the loaded graph
step r_paths    { SELECT * FROM cypher('iso_cache', $$ MATCH p = ()-[:R*]->() RETURN [n IN nodes(p) | n.i] $$) AS (p agtype) ORDER BY p; }
step r_count    { SELECT * FROM cypher('iso_cache', $$ MATCH p = ()-[:R*1..1]->() RETURN count(p) $$) AS (n agtype); }
step r_create   { SELECT * FROM cypher('iso_cache', $$ MATCH (a:N) WHERE a.i = 3 CREATE (a)-[:R]->(b:N) SET b.i = 5 $$) AS (r agtype); }
step r_save     { SAVEPOINT s; }
step r_undo     { ROLLBACK TO s; }
step r_commit   { COMMIT; }

# not visible before the commit, visible after it
permutation r_paths w_begin w_create r_paths w_commit r_paths
permutation r_paths w_begin w_merge r_paths w_commit r_paths
permutation r_paths w_begin w_set r_paths w_commit r_paths
permutation r_paths w_begin w_delete r_paths w_commit r_paths
permutation r_paths w_begin w_create r_paths w_rollback r_paths

# a repeatable read transaction keeps what it saw, a later one doesn't
permutation r_begin r_paths w_create r_paths r_commit r_paths
permutation r_begin r_paths w_begin w_delete r_paths w_commit r_paths r_commit r_paths

# own changes that are undone
permutation r_begin r_save r_create r_paths r_undo r_paths r_commit r_paths

# changes that no trigger reports
permutation r_count w_replica r_count
permutation r_count w_disabled r_count
permutation r_count w_generate r_count
