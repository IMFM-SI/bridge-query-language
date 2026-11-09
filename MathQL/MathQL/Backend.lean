import MathQL.Database
import MathQL.QueryJson
import MathQL.Typing
import MathQL.Postprocess
import MathQL.SQLite.Execute
import MathQL.SQLite.SchemaInfo
import MathQL.PostgreSQL.Execute
import Lean.Data.Json

/-! The selected backend and the request runner shared by every backend. A `Session` holds the
dataset, the signatures of the selected backend's registrations, and that backend's executor.
Checking, postprocessing and the response are the same whichever backend runs the SQL. -/

namespace MathQL

/-- An open connection to one dataset on one backend. -/
structure Session where
  /-- The shared description of the dataset -/
  database : Database
  /-- The selected backend's constant and SQL function signatures -/
  signatures : Signatures
  /-- Compile and run a checked query, giving the ordered rows, each its output columns in order -/
  execute : Query → IO (Except String (Array (List (Ident × Lean.Json))))

/-- A session over an open SQLite connection, with the registrations `R`. -/
def Session.ofSQLite (db : _root_.SQLite) (D : Database) (R : SQLite.Registrations) :
    IO Session := do
  let isSafeAlias ← SQLite.safeAliasPredicate db D
  return { database := D, signatures := R.signatures, execute := SQLite.execute db D R isSafeAlias }

/-- A session over the SQLite file at `path`, opened read-only. -/
def Session.openSQLite (path : System.FilePath) (D : Database) (R : SQLite.Registrations) :
    IO Session := do
  Session.ofSQLite (← _root_.SQLite.openWith path .readonly) D R

/-- A session on PostgreSQL: connect with the libpq connection string `conninfo` (empty for
libpq's environment variables and files alone), make the session read-only with an empty
`search_path`, so that nothing resolves through `public` (RUN-01, RUN-03), and check that the
dataset's objects exist in the schema `dbSchema`. Any failure is thrown: it is a startup error. -/
def Session.openPostgres (conninfo : String) (D : Database) (dbSchema : String)
    (R : PostgreSQL.Registrations) : IO Session := do
  let conn ← try Postgres.open conninfo catch e =>
    match Postgres.Error.ofIOError? e with
    | some pe => throw <| IO.userError s!"cannot connect to PostgreSQL: {pe.message.trimAscii}"
    | none => throw e
  Postgres.execScript conn
    "SET search_path = ''; SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY"
  let isSafeAlias ← PostgreSQL.checkSchema conn dbSchema D
  return { database := D, signatures := R.signatures,
           execute := PostgreSQL.execute conn D dbSchema R isSafeAlias }

/-- Run a checked query and postprocess each row, as a JSON array of rows, each an array of
`[name, value]` pairs: the output columns, then the postprocess entries. -/
def Session.run (s : Session) (q : Query) : IO (Except String Lean.Json) := do
  match ← s.execute q with
  | .error e => return .error e
  | .ok rows =>
    let funs := s.database.postFunction.map fun ⟨f, _, c⟩ => (f, c)
    let full := rows.map fun row =>
      row ++ evalPostprocess { ident := row, function := funs } q.postprocess
    return .ok (Lean.Json.arr (full.map fieldsToJson))
where
  fieldsToJson (lst : List (Ident × Lean.Json)) : Lean.Json :=
    .arr (lst.map (fun (x, j) => .arr #[.str x.name, j])).toArray

/-- Answer one request `Json` with its response `Json`. A failure while executing the query,
such as an error the database raises, becomes this request's error response (RUN-02); the
session stays usable for the next request. -/
def Session.handle (s : Session) (j : Lean.Json) : IO Lean.Json := do
  match j.getObjVal? "describe" with
  | .ok _ => return s.database.describe s.signatures.const
  | .error _ =>
    match Input.Query.fromJson j >>= checkQuery s.database s.signatures with
    | .error e => return Lean.Json.mkObj [("error", Lean.Json.str e)]
    | .ok q =>
      let result ← try s.run q catch e => pure (.error (toString e))
      match result with
      | .error e => return Lean.Json.mkObj [("error", Lean.Json.str e)]
      | .ok rows => return Lean.Json.mkObj [("rows", rows)]

end MathQL
