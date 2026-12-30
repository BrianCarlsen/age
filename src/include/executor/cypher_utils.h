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

#ifndef AG_CYPHER_UTILS_H
#define AG_CYPHER_UTILS_H

#include "access/heapam.h"
#include "nodes/execnodes.h"

#include "nodes/cypher_nodes.h"
#include "utils/tuplestore.h"
#include "utils/agtype.h"

/* declaration of a useful postgres macro that isn't in a header file */
#define DatumGetItemPointer(X)	 ((ItemPointer) DatumGetPointer(X))
#define ItemPointerGetDatum(X)	 PointerGetDatum(X)

/*
 * State shared by the clauses that write: CREATE, SET, REMOVE, DELETE and
 * MERGE. See cypher_write.c.
 */
typedef struct cypher_write_state
{
    const char *clause_name;
    bool terminal;                  /* last clause, returns no rows */
    Oid graph_oid;

    /* Write one input row. Returns false if no more rows are needed. */
    bool (*process_row)(CustomScanState *node);
    /* Optional: complete the clause after the last input row. */
    void (*finish)(CustomScanState *node, bool found_rows);
    /* Optional: check the result after all clauses of the statement ran. */
    void (*check)(CustomScanState *node);

    bool done;                      /* all input rows are written */
    bool checked;
    Tuplestorestate *rows;          /* result, unless terminal */
    TupleTableSlot *row_slot;       /* for reading from rows */
} cypher_write_state;

/* The scan states of all writing clauses start with these fields. */
typedef struct cypher_write_scan_state
{
    CustomScanState css;
    cypher_write_state write;
} cypher_write_scan_state;

void cypher_write_init(void);
void cypher_write_fini(void);
TupleTableSlot *exec_write_clause(CustomScanState *node);
void emit_write_clause_row(CustomScanState *node);
void rescan_write_clause(CustomScanState *node);
void end_write_clause(CustomScanState *node);

#define DELETE_VERTEX_HTAB_NAME "delete_vertex_htab"
#define DELETE_VERTEX_HTAB_SIZE 1000000

typedef struct cypher_create_custom_scan_state
{
    CustomScanState css;
    cypher_write_state write;
    CustomScan *cs;
    List *pattern;
    List *path_values;
    uint32 flags;
    TupleTableSlot *slot;
    Oid graph_oid;
} cypher_create_custom_scan_state;

typedef struct cypher_set_custom_scan_state
{
    CustomScanState css;
    cypher_write_state write;
    CustomScan *cs;
    cypher_update_information *set_list;
    int flags;
    HTAB *rel_cache;                /* labels opened by apply_update_list */
} cypher_set_custom_scan_state;

typedef struct cypher_delete_custom_scan_state
{
    CustomScanState css;
    cypher_write_state write;
    CustomScan *cs;
    cypher_delete_information *delete_data;
    int flags;
    List *edge_labels;
    Snapshot xact_snapshot;         /* while deleting edges, see delete_entity */

    /*
     * Deleted vertex IDs are stored in this hashtable.
     *
     * When a vertex item is deleted, it must be checked if there is any edges
     * connected to it. The connected edges are either deleted or an error is
     * thrown depending on the DETACH option. However, the check for connected
     * edges is not done immediately. Instead the deleted vertex IDs are stored
     * in the hashtable. Once all vertices are deleted, this hashtable is used
     * to process the connected edges with only one scan of the edge tables.
     *
     * Note on performance: Additional performance gain may be possible if
     * the standard DELETE .. USING .. command can be used instead of this
     * hashtable. Because Postgres may create a better plan to execute that
     * command depending on the statistics and available indexes on start_id
     * and end_id column.
     */
    HTAB *vertex_id_htab;
} cypher_delete_custom_scan_state;

typedef struct cypher_merge_custom_scan_state
{
    CustomScanState css;
    cypher_write_state write;
    CustomScan *cs;
    cypher_merge_information *merge_information;
    int flags;
    cypher_create_path *path;
    List *path_values;
    Oid graph_oid;
    AttrNumber merge_function_attr;
    struct created_path *created_paths_list;
    cypher_update_information *on_match_set_info;   /* NULL if not specified */
    cypher_update_information *on_create_set_info;   /* NULL if not specified */
    HTAB *rel_cache;                /* labels opened by apply_update_list */
} cypher_merge_custom_scan_state;

/* A label opened for SET/REMOVE/MERGE SET until the end of the statement */
typedef struct EntityRelCacheEntry
{
    char label_name[NAMEDATALEN];   /* hash key */
    ResultRelInfo *resultRelInfo;   /* relation with its open indexes */
    Oid index_oid;                  /* usable index on id, if any */
    bool rls_enabled;
    List *qualExprs;                /* USING policies for UPDATE */
    TupleTableSlot *rls_slot;       /* slot for old tuple (RLS check) */
} EntityRelCacheEntry;

/* Reusable SET logic callable from MERGE executor */
void apply_update_list(CustomScanState *node,
                       cypher_update_information *set_info,
                       HTAB **rel_cache);
void close_entity_rel_cache(HTAB **cache);

void clear_entity_slot(TupleTableSlot *elemTupleSlot);
TupleTableSlot *populate_vertex_tts(TupleTableSlot *elemTupleSlot,
                                    agtype_value *id, agtype_value *properties);
TupleTableSlot *populate_edge_tts(
    TupleTableSlot *elemTupleSlot, agtype_value *id, agtype_value *startid,
    agtype_value *endid, agtype_value *properties);

ResultRelInfo *create_entity_result_rel_info(EState *estate, char *graph_name,
                                             char *label_name);
void destroy_entity_result_rel_info(ResultRelInfo *result_rel_info);
void init_result_rel_info_generated(ResultRelInfo *result_rel_info,
                                    EState *estate);

bool entity_exists(EState *estate, Oid graph_oid, graphid id);
bool lock_vertex(EState *estate, Oid graph_oid, graphid id);
HeapTuple insert_entity_tuple(ResultRelInfo *resultRelInfo,
                              TupleTableSlot *elemTupleSlot,
                              EState *estate);

/* RLS support */
void setup_wcos(ResultRelInfo *resultRelInfo, EState *estate,
                CustomScanState *node, CmdType cmd);
List *setup_security_quals(ResultRelInfo *resultRelInfo, EState *estate,
                           CustomScanState *node, CmdType cmd);
bool check_security_quals(List *qualExprs, TupleTableSlot *slot,
                          ExprContext *econtext);
bool check_rls_for_tuple(Relation rel, HeapTuple tuple, CmdType cmd);

/* Hash table entry for caching RLS state per label */
typedef struct RLSCacheEntry
{
    Oid relid;                      /* hash key */
    /* Security quals (USING policies) for UPDATE/DELETE */
    List *qualExprs;
    TupleTableSlot *slot;           /* slot for old tuple (RLS check) */
    /* WCOs - used only in SET */
    List *withCheckOptions;
    List *withCheckOptionExprs;
} RLSCacheEntry;

/* Hash table entry for caching index OIDs per label */
typedef struct IndexCacheEntry {
    Oid relid;      /* hash key */
    Oid index_oid;
} IndexCacheEntry;

#endif
