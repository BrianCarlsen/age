# An edge must never be left without its start or end vertex, when one session
# creates the edge while another one deletes the vertex.

setup
{
    LOAD 'age';
    SET search_path = ag_catalog, public;
    SELECT count(create_graph('iso_edge'));
    SELECT * FROM cypher('iso_edge', $$ CREATE (a:N), (b:N) SET a.i = 1, b.i = 2 $$) AS (r agtype);
    SELECT count(create_elabel('iso_edge', 'R'));
}

teardown
{
    LOAD 'age';
    SET search_path = ag_catalog, public;
    SELECT count(drop_graph('iso_edge', true));
}

session creator
setup           { LOAD 'age'; SET search_path = ag_catalog, public; }
step c_rc       { BEGIN ISOLATION LEVEL READ COMMITTED; }
step c_rr       { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step c_read     { SELECT * FROM cypher('iso_edge', $$ MATCH (n:N) RETURN count(n) $$) AS (n agtype); }
step c_create   { SELECT * FROM cypher('iso_edge', $$ MATCH (a:N), (b:N) WHERE a.i = 1 AND b.i = 2 CREATE (a)-[:R]->(b) $$) AS (r agtype); }
step c_merge    { SELECT * FROM cypher('iso_edge', $$ MATCH (a:N), (b:N) WHERE a.i = 1 AND b.i = 2 MERGE (a)-[:R]->(b) $$) AS (r agtype); }
step c_commit   { COMMIT; }

session deleter
setup           { LOAD 'age'; SET search_path = ag_catalog, public; }
step d_rc       { BEGIN ISOLATION LEVEL READ COMMITTED; }
step d_rr       { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step d_read     { SELECT * FROM cypher('iso_edge', $$ MATCH (n:N) RETURN count(n) $$) AS (n agtype); }
step d_delete   { SELECT * FROM cypher('iso_edge', $$ MATCH (b:N) WHERE b.i = 2 DELETE b $$) AS (r agtype); }
step d_detach   { SELECT * FROM cypher('iso_edge', $$ MATCH (b:N) WHERE b.i = 2 DETACH DELETE b $$) AS (r agtype); }
step d_commit   { COMMIT; }

session updater
setup           { LOAD 'age'; SET search_path = ag_catalog, public; }
step u_set      { SELECT * FROM cypher('iso_edge', $$ MATCH (b:N) WHERE b.i = 2 SET b.x = 1 $$) AS (r agtype); }

session checker
setup           { SET search_path = ag_catalog, public; }
step k_dangling { SELECT count(*) AS edges, count(*) FILTER (WHERE NOT EXISTS (SELECT 1 FROM iso_edge._ag_label_vertex v WHERE v.id = e.end_id)) AS dangling FROM iso_edge."R" e; }

permutation c_rc d_rc c_read d_read c_create d_delete c_commit d_commit k_dangling
permutation c_rc d_rc c_read d_read d_delete c_create d_commit c_commit k_dangling
permutation c_rc d_rc c_read d_read u_set c_create d_delete c_commit d_commit k_dangling
permutation c_rc d_rc c_read d_read u_set d_delete c_create d_commit c_commit k_dangling
permutation c_rc d_rc c_read d_read c_create d_detach c_commit d_commit k_dangling
permutation c_rc d_rc c_read d_read d_detach c_create d_commit c_commit k_dangling
permutation c_rc d_rc c_read d_read u_set c_create d_detach c_commit d_commit k_dangling
permutation c_rc d_rc c_read d_read u_set d_detach c_create d_commit c_commit k_dangling
permutation c_rc d_rc c_read d_read c_merge d_delete c_commit d_commit k_dangling
permutation c_rc d_rc c_read d_read d_delete c_merge d_commit c_commit k_dangling
permutation c_rc d_rc c_read d_read u_set c_merge d_delete c_commit d_commit k_dangling
permutation c_rc d_rc c_read d_read u_set d_delete c_merge d_commit c_commit k_dangling
permutation c_rc d_rc c_read d_read c_merge d_detach c_commit d_commit k_dangling
permutation c_rc d_rc c_read d_read d_detach c_merge d_commit c_commit k_dangling
permutation c_rc d_rc c_read d_read u_set c_merge d_detach c_commit d_commit k_dangling
permutation c_rc d_rc c_read d_read u_set d_detach c_merge d_commit c_commit k_dangling
permutation c_rr d_rr c_read d_read c_create d_delete c_commit d_commit k_dangling
permutation c_rr d_rr c_read d_read d_delete c_create d_commit c_commit k_dangling
permutation c_rr d_rr c_read d_read u_set c_create d_delete c_commit d_commit k_dangling
permutation c_rr d_rr c_read d_read u_set d_delete c_create d_commit c_commit k_dangling
permutation c_rr d_rr c_read d_read c_create d_detach c_commit d_commit k_dangling
permutation c_rr d_rr c_read d_read d_detach c_create d_commit c_commit k_dangling
permutation c_rr d_rr c_read d_read u_set c_create d_detach c_commit d_commit k_dangling
permutation c_rr d_rr c_read d_read u_set d_detach c_create d_commit c_commit k_dangling
permutation c_rr d_rr c_read d_read c_merge d_delete c_commit d_commit k_dangling
permutation c_rr d_rr c_read d_read d_delete c_merge d_commit c_commit k_dangling
permutation c_rr d_rr c_read d_read u_set c_merge d_delete c_commit d_commit k_dangling
permutation c_rr d_rr c_read d_read u_set d_delete c_merge d_commit c_commit k_dangling
permutation c_rr d_rr c_read d_read c_merge d_detach c_commit d_commit k_dangling
permutation c_rr d_rr c_read d_read d_detach c_merge d_commit c_commit k_dangling
permutation c_rr d_rr c_read d_read u_set c_merge d_detach c_commit d_commit k_dangling
permutation c_rr d_rr c_read d_read u_set d_detach c_merge d_commit c_commit k_dangling
