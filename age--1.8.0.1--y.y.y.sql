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
