import MathQL.Database
import MathQL.PostgreSQL.Compile
import MathQL.PostgreSQL.SchemaInfo
import Postgres
import Lean.Data.Json

/-! Execution of a type-checked query on a PostgreSQL connection, producing the ordered result
rows. Values arrive as text; each cell is decoded at its column's checked MathQL type: `bigint`
text to an exact integer, `t`/`f` to a boolean, `jsonb` text through `Lean.Json.parse`, and SQL
NULL to `null` (TYPE-04). Postprocessing is not done here. -/

namespace MathQL.PostgreSQL

/-- Decode column `i` of the current row at the MathQL type `t`. -/
def decodeCell (stmt : Postgres.Stmt) (i : Nat) (t : Ty) : IO Lean.Json := do
  let col := i.toInt32
  if ← stmt.columnIsNull col then return .null
  let s ← stmt.columnText col
  match t with
  | .int =>
    match s.toInt? with
    | some n => return .num n
    | none => throw <| IO.userError s!"expected an integer in column {i}, got {s}"
  | .bool =>
    match s with
    | "t" => return .bool true
    | "f" => return .bool false
    | _ => throw <| IO.userError s!"expected a boolean in column {i}, got {s}"
  | .string => return .str s
  | .list _ | .prod _ =>
    match Lean.Json.parse s with
    | .ok j => return j
    | .error e => throw <| IO.userError s!"expected JSON in column {i}: {e}"

/-- Compile a type-checked query with the registrations `R` for the dataset `D` in the schema
`dbSchema`, and run it on `conn`, giving the rows in order, each its output columns in order. A
database error propagates as an exception, for the caller to turn into an error response. -/
def execute (conn : Postgres.Conn) (D : Database) (dbSchema : String) (R : Registrations)
    (isSafeAlias : String → Bool) (q : Query) :
    IO (Except String (Array (List (Ident × Lean.Json)))) := do
  match compileQuery D dbSchema R isSafeAlias q with
  | .error e => return .error e
  | .ok sql =>
    try
      let stmt ← Postgres.prepare conn (toString sql)
      for h : i in [0:sql.params.size] do
        stmt.bindText (i + 1).toInt32 sql.params[i]
      let mut rows := #[]
      while (← stmt.step) do
        let row ← q.output.zipIdx.mapM fun ((x, t, _), i) => do
          return (x, ← decodeCell stmt i t)
        rows := rows.push row
      return .ok rows
    catch e =>
      match Postgres.Error.ofIOError? e with
      | some pe => return .error s!"{errorText pe.message} (SQLSTATE {pe.sqlstate})"
      | none => throw e
where
  /-- libpq's message without its `ERROR:` prefix and trailing newline. -/
  errorText (m : String) : String :=
    let m := m.trimAscii.toString
    if m.startsWith "ERROR:" then (m.drop 6).trimAscii.toString else m

end MathQL.PostgreSQL
