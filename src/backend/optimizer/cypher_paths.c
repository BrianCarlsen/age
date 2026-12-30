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

#include "postgres.h"

#include "catalog/pg_type_d.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "optimizer/planner.h"
#include "utils/fmgroids.h"
#include "rewrite/rewriteManip.h"

#include "catalog/ag_catalog.h"
#include "optimizer/pathnode.h"
#include "optimizer/paths.h"

#include "optimizer/cypher_pathnode.h"
#include "optimizer/cypher_createplan.h"
#include "optimizer/cypher_paths.h"
#include "utils/ag_func.h"

typedef enum cypher_clause_kind
{
    CYPHER_CLAUSE_NONE,
    CYPHER_CLAUSE_CREATE,
    CYPHER_CLAUSE_SET,
    CYPHER_CLAUSE_DELETE,
    CYPHER_CLAUSE_MERGE
} cypher_clause_kind;

static set_rel_pathlist_hook_type prev_set_rel_pathlist_hook;
static planner_hook_type prev_planner_hook;

static void set_rel_pathlist(PlannerInfo *root, RelOptInfo *rel, Index rti,
                             RangeTblEntry *rte);
static cypher_clause_kind get_cypher_clause_kind(RangeTblEntry *rte);
static void handle_cypher_create_clause(PlannerInfo *root, RelOptInfo *rel,
                                        Index rti, RangeTblEntry *rte);
static void handle_cypher_set_clause(PlannerInfo *root, RelOptInfo *rel,
                                     Index rti, RangeTblEntry *rte);
static void handle_cypher_delete_clause(PlannerInfo *root, RelOptInfo *rel,
                                        Index rti, RangeTblEntry *rte);
static void handle_cypher_merge_clause(PlannerInfo *root, RelOptInfo *rel,
                                        Index rti, RangeTblEntry *rte);

static PlannedStmt *cypher_planner(Query *parse, const char *query_string,
                                   int cursor_options, ParamListInfo params);
static bool protect_write_clauses(Node *node, void *context);
static Node *hide_condition(Node *condition);
static bool hide_conditions(Node *node, void *context);

void set_rel_pathlist_init(void)
{
    prev_planner_hook = planner_hook;
    planner_hook = cypher_planner;

    prev_set_rel_pathlist_hook = set_rel_pathlist_hook;
    set_rel_pathlist_hook = set_rel_pathlist;
}

void set_rel_pathlist_fini(void)
{
    planner_hook = prev_planner_hook;
    set_rel_pathlist_hook = prev_set_rel_pathlist_hook;
}

static PlannedStmt *call_planner(Query *parse, const char *query_string,
                                 int cursor_options, ParamListInfo params)
{
    if (prev_planner_hook)
    {
        return prev_planner_hook(parse, query_string, cursor_options, params);
    }

    return standard_planner(parse, query_string, cursor_options, params);
}

static PlannedStmt *cypher_planner(Query *parse, const char *query_string,
                                   int cursor_options, ParamListInfo params)
{
    PlannedStmt *stmt;
    Query *original;
    int num_clauses = 0;
    int saved_num_plans;

    if (is_age_extension_exists())
    {
        protect_write_clauses((Node *) parse, &num_clauses);
    }

    if (num_clauses == 0)
    {
        return call_planner(parse, query_string, cursor_options, params);
    }

    /* planning can start the planning of another query */
    saved_num_plans = num_write_plans;

    /* the planner modifies its input */
    original = copyObject(parse);

    num_write_plans = 0;
    stmt = call_planner(parse, query_string, cursor_options, params);

    /*
     * If the planner finds that a WHERE is never true, it doesn't plan the
     * subqueries that the WHERE applies to, and their writes are lost. Plan
     * again, and hide the conditions from it.
     */
    if (num_write_plans < num_clauses)
    {
        hide_conditions((Node *) original, NULL);

        num_write_plans = 0;
        stmt = call_planner(original, query_string, cursor_options, params);
    }

    /* never skip a write silently */
    if (num_write_plans < num_clauses)
    {
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("a cypher clause that writes would not be executed"),
                 errdetail("The result of the clause is not used by the query, or is always filtered out.")));
    }

    num_write_plans = saved_num_plans;

    return stmt;
}

/*
 * Replace each condition by CASE WHEN condition THEN true ELSE random() < 0
 * END. This selects the same rows, but the planner can't tell in advance that
 * it is never true.
 */
static Node *hide_condition(Node *condition)
{
    CaseExpr *expr;
    CaseWhen *when;
    Expr *random_value;
    Expr *zero;

    if (condition == NULL)
    {
        return NULL;
    }

    if (IsA(condition, List))
    {
        condition = (Node *) make_ands_explicit((List *) condition);
    }

    when = makeNode(CaseWhen);
    when->expr = (Expr *) condition;
    when->result = (Expr *) makeBoolConst(true, false);
    when->location = -1;

    random_value = (Expr *) makeFuncExpr(F_RANDOM_, FLOAT8OID, NIL, InvalidOid,
                                         InvalidOid, COERCE_EXPLICIT_CALL);
    zero = (Expr *) makeConst(FLOAT8OID, -1, InvalidOid, sizeof(float8),
                              Float8GetDatum(0), false, FLOAT8PASSBYVAL);

    expr = makeNode(CaseExpr);
    expr->casetype = BOOLOID;
    expr->args = list_make1(when);
    expr->defresult = (Expr *) makeFuncExpr(F_FLOAT8LT, BOOLOID,
                                            list_make2(random_value, zero),
                                            InvalidOid, InvalidOid,
                                            COERCE_EXPLICIT_CALL);
    expr->location = -1;

    return (Node *) expr;
}

static bool hide_conditions(Node *node, void *context)
{
    if (node == NULL)
    {
        return false;
    }

    if (IsA(node, Query))
    {
        Query *query = (Query *) node;

        query->havingQual = hide_condition(query->havingQual);

        return query_tree_walker(query, hide_conditions, context, 0);
    }

    if (IsA(node, FromExpr))
    {
        FromExpr *from = (FromExpr *) node;

        from->quals = hide_condition(from->quals);
    }

    return expression_tree_walker(node, hide_conditions, context);
}

/*
 * Keep the planner from moving anything across a clause that writes.
 *
 * A writing clause is a subquery of the clause that follows it. The planner
 * would push a WHERE of that clause into the subquery, so that rows are
 * filtered before they are written, and would drop a subquery whose rows it can
 * prove to be unnecessary. To prevent both, put each writing clause into a
 * subquery of its own, SELECT ... OFFSET 0, which the planner doesn't optimize
 * across. The context counts them.
 */
static bool protect_write_clauses(Node *node, void *context)
{
    RangeTblEntry *rte;
    RangeTblEntry *write_rte;
    RangeTblRef *rtr;
    Query *query;
    ListCell *lc;

    if (node == NULL)
    {
        return false;
    }

    if (IsA(node, Query))
    {
        return query_tree_walker((Query *) node, protect_write_clauses,
                                 context, QTW_EXAMINE_RTES_AFTER);
    }

    if (!IsA(node, RangeTblEntry))
    {
        return expression_tree_walker(node, protect_write_clauses, context);
    }

    rte = (RangeTblEntry *) node;
    if (get_cypher_clause_kind(rte) == CYPHER_CLAUSE_NONE)
    {
        return false;
    }

    (*(int *) context)++;

    write_rte = makeNode(RangeTblEntry);
    write_rte->rtekind = RTE_SUBQUERY;
    write_rte->subquery = rte->subquery;
    write_rte->alias = copyObject(rte->alias);
    write_rte->eref = copyObject(rte->eref);
    write_rte->inFromCl = true;

    /* what it refers to outside of itself is one level further up now */
    IncrementVarSublevelsUp((Node *) write_rte->subquery, 1, 1);

    rtr = makeNode(RangeTblRef);
    rtr->rtindex = 1;

    query = makeNode(Query);
    query->commandType = CMD_SELECT;
    query->querySource = QSRC_ORIGINAL;
    query->canSetTag = true;
    query->rtable = list_make1(write_rte);
    query->jointree = makeFromExpr(list_make1(rtr), NULL);
    query->limitOffset = (Node *) makeConst(INT8OID, -1, InvalidOid,
                                            sizeof(int64), Int64GetDatum(0),
                                            false, FLOAT8PASSBYVAL);
    query->limitOption = LIMIT_OPTION_COUNT;

    foreach (lc, write_rte->subquery->targetList)
    {
        TargetEntry *te = lfirst(lc);
        Expr *expr;

        if (te->resjunk)
        {
            continue;
        }

        /* the last column only marks the clause, it has no value */
        if (lnext(write_rte->subquery->targetList, lc) == NULL)
        {
            expr = (Expr *) makeNullConst(exprType((Node *) te->expr),
                                          exprTypmod((Node *) te->expr),
                                          exprCollation((Node *) te->expr));
        }
        else
        {
            expr = (Expr *) makeVarFromTargetEntry(1, te);
        }

        query->targetList = lappend(query->targetList,
                                    makeTargetEntry(expr, te->resno,
                                                    te->resname, false));
    }

    rte->subquery = query;

    return false;
}

static void set_rel_pathlist(PlannerInfo *root, RelOptInfo *rel, Index rti,
                             RangeTblEntry *rte)
{
    if (prev_set_rel_pathlist_hook)
    {
        prev_set_rel_pathlist_hook(root, rel, rti, rte);
    }

    if (!is_age_extension_exists())
    {
        return;
    }

    switch (get_cypher_clause_kind(rte))
    {
    case CYPHER_CLAUSE_CREATE:
        handle_cypher_create_clause(root, rel, rti, rte);
        break;
    case CYPHER_CLAUSE_SET:
        handle_cypher_set_clause(root, rel, rti, rte);
        break;
    case CYPHER_CLAUSE_DELETE:
        handle_cypher_delete_clause(root, rel, rti, rte);
        break;
    case CYPHER_CLAUSE_MERGE:
        handle_cypher_merge_clause(root, rel, rti, rte);
        break;
    case CYPHER_CLAUSE_NONE:
        break;
    default:
        ereport(ERROR, (errmsg_internal("invalid cypher_clause_kind")));
    }
}

/*
 * Check to see if the rte is a Cypher clause. An rte is only a Cypher clause
 * if it is a subquery, with the last entry in its target list, that is a
 * FuncExpr.
 */
static cypher_clause_kind get_cypher_clause_kind(RangeTblEntry *rte)
{
    TargetEntry *te;
    FuncExpr *fe;

    /* If it's not a subquery, it's not a Cypher clause. */
    if (rte->rtekind != RTE_SUBQUERY)
        return CYPHER_CLAUSE_NONE;

    /* Make sure the targetList isn't NULL. NULL means potential EXIST subclause */
    if (rte->subquery->targetList == NULL)
        return CYPHER_CLAUSE_NONE;

    /* A Cypher clause function is always the last entry. */
    te = llast(rte->subquery->targetList);

    /* If the last entry is not a FuncExpr, it's not a Cypher clause. */
    if (!IsA(te->expr, FuncExpr))
        return CYPHER_CLAUSE_NONE;

    fe = (FuncExpr *)te->expr;

    if (is_oid_ag_func(fe->funcid, CREATE_CLAUSE_FUNCTION_NAME))
        return CYPHER_CLAUSE_CREATE;
    if (is_oid_ag_func(fe->funcid, SET_CLAUSE_FUNCTION_NAME))
        return CYPHER_CLAUSE_SET;
    if (is_oid_ag_func(fe->funcid, DELETE_CLAUSE_FUNCTION_NAME))
        return CYPHER_CLAUSE_DELETE;
    if (is_oid_ag_func(fe->funcid, MERGE_CLAUSE_FUNCTION_NAME))
        return CYPHER_CLAUSE_MERGE;
    else
        return CYPHER_CLAUSE_NONE;
}

/* replace all possible paths with our CustomPath */
static void handle_cypher_delete_clause(PlannerInfo *root, RelOptInfo *rel,
                                        Index rti, RangeTblEntry *rte)
{
    TargetEntry *te;
    FuncExpr *fe;
    List *custom_private;
    CustomPath *cp;

    /* Add the pattern to the CustomPath */
    te = (TargetEntry *)llast(rte->subquery->targetList);
    fe = (FuncExpr *)te->expr;
    /* pass the const that holds the data structure to the path. */
    custom_private = fe->args;

    cp = create_cypher_delete_path(root, rel, custom_private);

    /* Discard any preexisting paths */
    rel->pathlist = NIL;
    rel->partial_pathlist = NIL;

    add_path(rel, (Path *)cp);
}

/*
 * Take the paths possible for the RelOptInfo that represents our
 * _cypher_delete_clause function replace them with our delete clause
 * path. The original paths will be children to the new delete path.
 */
static void handle_cypher_create_clause(PlannerInfo *root, RelOptInfo *rel,
                                        Index rti, RangeTblEntry *rte)
{
    TargetEntry *te;
    FuncExpr *fe;
    List *custom_private;
    CustomPath *cp;

    /* Add the pattern to the CustomPath */
    te = (TargetEntry *)llast(rte->subquery->targetList);
    fe = (FuncExpr *)te->expr;
    /* pass the const that holds the data structure to the path. */
    custom_private = fe->args;

    cp = create_cypher_create_path(root, rel, custom_private);

    /* Discard any preexisting paths, they should be under the cp path */
    rel->pathlist = NIL;
    rel->partial_pathlist = NIL;

    /* Add the new path to the rel. */
    add_path(rel, (Path *)cp);
}

/* replace all possible paths with our CustomPath */
static void handle_cypher_set_clause(PlannerInfo *root, RelOptInfo *rel,
                                     Index rti, RangeTblEntry *rte)
{
    TargetEntry *te;
    FuncExpr *fe;
    List *custom_private;
    CustomPath *cp;

    /* Add the pattern to the CustomPath */
    te = (TargetEntry *)llast(rte->subquery->targetList);
    fe = (FuncExpr *)te->expr;
    /* pass the const that holds the data structure to the path. */
    custom_private = fe->args;

    cp = create_cypher_set_path(root, rel, custom_private);

    /* Discard any preexisting paths */
    rel->pathlist = NIL;
    rel->partial_pathlist = NIL;

    add_path(rel, (Path *)cp);
}

/* replace all possible paths with our CustomPath */
static void handle_cypher_merge_clause(PlannerInfo *root, RelOptInfo *rel,
                                        Index rti, RangeTblEntry *rte)
{
    TargetEntry *te;
    FuncExpr *fe;
    List *custom_private;
    CustomPath *cp;

    /* Add the pattern to the CustomPath */
    te = (TargetEntry *)llast(rte->subquery->targetList);
    fe = (FuncExpr *)te->expr;
    /* pass the const that holds the data structure to the path. */
    custom_private = fe->args;

    cp = create_cypher_merge_path(root, rel, custom_private);

    /* Discard any preexisting paths */
    rel->pathlist = NIL;
    rel->partial_pathlist = NIL;

    add_path(rel, (Path *)cp);
}
