import MathQL.PostgreSQL.SQLExpr

/-! A PostgreSQL `SELECT` together with its bound values (SQL-03). -/

namespace MathQL.PostgreSQL.SQL

/-- A PostgreSQL `SELECT` query: the base tables with their aliases, the hoisted joins (each a
table, its alias, and the columnwise equalities forming the `ON` condition), the output
columns each with its alias, the condition, the ordering, the limit, and the parameter values
in order (`params[0]` is `$1`). Tables are `(schema, table)`. -/
structure Query where
  froms : List ((String × String) × String)
  joins : List ((String × String) × String × List (String × Expr))
  /-- The alias of the one-row source used when there are joins but no base table -/
  unitAlias : String
  output : List (Expr × String)
  cond : Expr
  order : List (Expr × Direction)
  limit : Option Expr
  params : Array String

/-- Render a query to PostgreSQL text. Base tables are `CROSS JOIN`ed before the hoisted
`LEFT JOIN`s, so a join condition may refer to any base table (SQL-01). A query selecting no
column renders `SELECT 1`; a query over no table has no `FROM`, unless there are joins, which
then hang off an aliased `(SELECT 1)`. -/
def renderQuery (q : Query) : String :=
  let table := fun ((schema, name) : String × String) => renderQualified schema name
  let joins := String.join <| q.joins.map fun ((t, alias, eqs) :
      (String × String) × String × List (String × Expr)) =>
    let conds := eqs.map fun (col, e) => s!"{alias}.{renderIdent col} = {renderExpr e}"
    let on := if conds.isEmpty then "TRUE" else " AND ".intercalate conds
    s!" LEFT JOIN {table t} AS {alias} ON {on}"
  let from_ := match q.froms with
    | [] => if q.joins.isEmpty then "" else s!" FROM (SELECT 1) AS {q.unitAlias}"
    | froms => " FROM " ++ " CROSS JOIN ".intercalate (froms.map fun ((t, alias) :
        (String × String) × String) => s!"{table t} AS {alias}")
  let cols := match q.output with
    | [] => "1"
    | output => ", ".intercalate (output.map fun ((e, alias) : Expr × String) =>
        s!"{renderExpr e} AS {alias}")
  let order := match q.order with
    | [] => ""
    | es => " ORDER BY " ++ ", ".intercalate (es.map fun (e, d) => s!"{renderExpr e} {renderDir d}")
  let limit := match q.limit with | some e => s!" LIMIT {renderExpr e}" | none => ""
  s!"SELECT {cols}{from_}{joins} WHERE {renderExpr q.cond}{order}{limit}"

instance : ToString Query := ⟨renderQuery⟩

end MathQL.PostgreSQL.SQL
