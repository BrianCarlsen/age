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

/*
 * Execution of the clauses that write: CREATE, SET, REMOVE, DELETE and MERGE.
 *
 * In Cypher a clause is finished before the next one starts: it writes for all
 * of its input rows, whatever later clauses do with its result, and a later
 * clause sees everything that it wrote. PostgreSQL runs a plan on demand
 * instead. A join can read one side before the other has written, and a LIMIT,
 * or a join without matches, stops asking for rows before all of them are
 * written.
 *
 * Therefore the writing clauses of a statement are run to completion, in the
 * order they are written in, before the plan itself starts. Each one keeps its
 * result rows, and the plan reads them from there. The planner cooperates by
 * not moving anything across a writing clause, see protect_write_clauses().
 *
 * Visibility
 *
 * A clause reads its input with the command id that was current when it
 * started, so it never sees its own writes. It writes with later command ids.
 * When it is finished, the command id of the snapshot is advanced past them.
 */

#include "postgres.h"

#include "parser/parsetree.h"
#include "catalog/ag_catalog.h"
#include "access/xact.h"
#include "executor/executor.h"
#include "miscadmin.h"
#include "nodes/nodeFuncs.h"

#include "executor/cypher_executor.h"
#include "executor/cypher_utils.h"
#include "utils/age_global_graph.h"

static ExecutorRun_hook_type prev_ExecutorRun_hook = NULL;

static void write_ExecutorRun(QueryDesc *queryDesc, ScanDirection direction,
                              uint64 count);
static void report_sql_writes(PlannedStmt *stmt);
static bool is_write_clause(PlanState *ps);
static bool visit_write_clauses(PlanState *ps, void *visit);
static void run_write_clause(CustomScanState *node);
static void check_write_clause(CustomScanState *node);

typedef void (*write_clause_visitor)(CustomScanState *node);

void cypher_write_init(void)
{
    prev_ExecutorRun_hook = ExecutorRun_hook;
    ExecutorRun_hook = write_ExecutorRun;
}

void cypher_write_fini(void)
{
    ExecutorRun_hook = prev_ExecutorRun_hook;
}

/*
 * Report the changes that SQL makes to the tables of a graph, before they are
 * made. The triggers on these tables report them too, but they can be disabled,
 * aren't fired if session_replication_role is replica, and are fired after row
 * triggers, which can query the graph.
 */
static void report_sql_writes(PlannedStmt *stmt)
{
    ListCell *lc;

    if (stmt->resultRelations == NIL || !is_age_extension_exists())
    {
        return;
    }

    foreach(lc, stmt->resultRelations)
    {
        RangeTblEntry *rte = rt_fetch(lfirst_int(lc), stmt->rtable);
        Oid graph_oid = get_graph_oid_for_table(rte->relid);

        if (OidIsValid(graph_oid))
        {
            increment_graph_version(graph_oid);
        }
    }
}

/* Run the writing clauses of a statement before anything else in its plan. */
static void write_ExecutorRun(QueryDesc *queryDesc, ScanDirection direction,
                              uint64 count)
{
    if (!ScanDirectionIsNoMovement(direction))
    {
        EState *estate = queryDesc->estate;
        MemoryContext old_context;

        old_context = MemoryContextSwitchTo(estate->es_query_cxt);

        report_sql_writes(queryDesc->plannedstmt);
        visit_write_clauses(queryDesc->planstate, run_write_clause);
        visit_write_clauses(queryDesc->planstate, check_write_clause);

        MemoryContextSwitchTo(old_context);
    }

    if (prev_ExecutorRun_hook)
    {
        prev_ExecutorRun_hook(queryDesc, direction, count);
    }
    else
    {
        standard_ExecutorRun(queryDesc, direction, count);
    }
}

static bool is_write_clause(PlanState *ps)
{
    const CustomExecMethods *methods;

    if (!IsA(ps, CustomScanState))
    {
        return false;
    }

    methods = ((CustomScanState *) ps)->methods;

    return methods == &cypher_create_exec_methods ||
           methods == &cypher_set_exec_methods ||
           methods == &cypher_delete_exec_methods ||
           methods == &cypher_merge_exec_methods;
}

/*
 * Call a function for each writing clause in a plan, the first clause of the
 * statement first. The input of a clause is below it in the plan.
 *
 * Subplans of expressions are left out. They can depend on parameters, or not
 * be needed at all. A clause in one runs when it is first asked for a row.
 */
static bool visit_write_clauses(PlanState *ps, void *visit)
{
    List *init_plans;
    List *sub_plans;

    if (ps == NULL)
    {
        return false;
    }

    init_plans = ps->initPlan;
    sub_plans = ps->subPlan;
    ps->initPlan = NIL;
    ps->subPlan = NIL;

    PG_TRY();
    {
        planstate_tree_walker(ps, visit_write_clauses, visit);
    }
    PG_FINALLY();
    {
        ps->initPlan = init_plans;
        ps->subPlan = sub_plans;
    }
    PG_END_TRY();

    if (is_write_clause(ps))
    {
        ((write_clause_visitor) visit)((CustomScanState *) ps);
    }

    return false;
}

/* Write everything that a clause has to write, and keep its result rows. */
static void run_write_clause(CustomScanState *node)
{
    cypher_write_state *write = &((cypher_write_scan_state *) node)->write;
    EState *estate = node->ss.ps.state;
    ExprContext *econtext = node->ss.ps.ps_ExprContext;
    PlanState *input = node->ss.ps.lefttree;
    CommandId first_cid;
    CommandId read_cid;
    bool found_rows = false;
    bool more = true;

    if (write->done)
    {
        return;
    }

    /* clauses before this one, unless they ran already */
    visit_write_clauses(input, run_write_clause);

    first_cid = GetCurrentCommandId(false);
    read_cid = estate->es_snapshot->curcid;

    if (!write->terminal)
    {
        write->rows = tuplestore_begin_heap(false, false, work_mem);
        write->row_slot = ExecInitExtraTupleSlot(
            estate, ExecGetResultType(&node->ss.ps), &TTSOpsMinimalTuple);
    }

    while (more)
    {
        TupleTableSlot *slot;

        CHECK_FOR_INTERRUPTS();

        /* release the scratch memory of the preceding row */
        ResetExprContext(econtext);
        ResetPerTupleExprContext(estate);

        /* read as of the start of this clause */
        estate->es_snapshot->curcid = read_cid;
        slot = ExecProcNode(input);

        /* write as of now */
        estate->es_snapshot->curcid = GetCurrentCommandId(false);

        if (TupIsNull(slot))
        {
            break;
        }

        found_rows = true;

        /* the clauses work on the row that the input was projected from */
        econtext->ecxt_scantuple =
            input->ps_ProjInfo->pi_exprContext->ecxt_scantuple;

        more = write->process_row(node);

        CommandCounterIncrement();

        if (!write->terminal)
        {
            estate->es_snapshot->curcid = GetCurrentCommandId(false);
            emit_write_clause_row(node);
        }
    }

    if (write->finish != NULL)
    {
        write->finish(node, found_rows);
        CommandCounterIncrement();
    }

    /* from here on, everything that was written is visible */
    if (GetCurrentCommandId(false) != first_cid)
    {
        estate->es_snapshot->curcid = GetCurrentCommandId(false);

        /* cached copies of the graph are out of date */
        increment_graph_version(write->graph_oid);
    }
    else
    {
        estate->es_snapshot->curcid = read_cid;
    }

    write->done = true;
}

/* Add the current row to the result of a clause. */
void emit_write_clause_row(CustomScanState *node)
{
    cypher_write_state *write = &((cypher_write_scan_state *) node)->write;
    ExprContext *econtext = node->ss.ps.ps_ExprContext;

    econtext->ecxt_scantuple = ExecProject(node->ss.ps.lefttree->ps_ProjInfo);

    tuplestore_puttupleslot(write->rows, ExecProject(node->ss.ps.ps_ProjInfo));
}

/* Perform the final check of a clause, once. */
static void check_write_clause(CustomScanState *node)
{
    cypher_write_state *write = &((cypher_write_scan_state *) node)->write;

    if (write->check != NULL && write->done && !write->checked)
    {
        write->checked = true;
        write->check(node);
    }
}

/* ExecCustomScan callback: return the next result row of the clause. */
TupleTableSlot *exec_write_clause(CustomScanState *node)
{
    cypher_write_state *write = &((cypher_write_scan_state *) node)->write;
    TupleTableSlot *result = node->ss.ps.ps_ResultTupleSlot;
    int natts;

    /* only necessary for a clause in a subplan */
    run_write_clause(node);

    if (write->terminal)
    {
        return NULL;
    }

    if (!tuplestore_gettupleslot(write->rows, true, false, write->row_slot))
    {
        return ExecClearTuple(result);
    }

    /* the nodes above are set up to read a virtual tuple */
    slot_getallattrs(write->row_slot);
    natts = result->tts_tupleDescriptor->natts;

    ExecClearTuple(result);
    memcpy(result->tts_values, write->row_slot->tts_values,
           natts * sizeof(Datum));
    memcpy(result->tts_isnull, write->row_slot->tts_isnull,
           natts * sizeof(bool));

    return ExecStoreVirtualTuple(result);
}

/* ReScanCustomScan callback: return the same rows again, write nothing. */
void rescan_write_clause(CustomScanState *node)
{
    cypher_write_state *write = &((cypher_write_scan_state *) node)->write;

    if (node->ss.ps.chgParam != NULL)
    {
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("cypher %s clause cannot be repeated for each row of another query",
                        write->clause_name)));
    }

    if (write->rows != NULL)
    {
        tuplestore_rescan(write->rows);
    }
}

/* To be called by the EndCustomScan callbacks. */
void end_write_clause(CustomScanState *node)
{
    cypher_write_state *write = &((cypher_write_scan_state *) node)->write;

    /* a clause in a subplan is checked here */
    check_write_clause(node);

    if (write->rows != NULL)
    {
        ExecClearTuple(write->row_slot);
        tuplestore_end(write->rows);
        write->rows = NULL;
    }

    ExecEndNode(node->ss.ps.lefttree);
}
