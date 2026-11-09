import MathQL.GraphsSmallDB
import MathQL.SymObSmallDB
import MathQL.SQLite.Constants
import MathQL.SQLite.Functions
import MathQL.PostgreSQL.Constants
import MathQL.PostgreSQL.Functions
import MathQL.Backend

/-! The `mathql` executable: a persistent process answering queries over stdin/stdout.

    mathql [dataset] [sqlite-path]
    mathql [dataset] --backend postgres [--connection CONNINFO]

It opens the dataset once, then reads one JSON request per line and writes one JSON response
per line: `{"rows": …}` on success, `{"error": …}` on failure. Configuration, connection and
metadata failures are reported on stderr with a nonzero exit before any request is read
(RUN-02). This is the transport the MCP server (`python/src/mathql_mcp`) speaks to. -/

open MathQL

/-- Read requests line by line until end of input, answering each on its own line. -/
partial def loop (s : Session) : IO Unit := do
  let stdin ← IO.getStdin
  let line ← stdin.getLine
  if line.isEmpty then
    pure ()                                   -- end of input
  else
    let request := line.trimAscii.toString
    if request.isEmpty then
      loop s                                  -- blank line, skip
    else
      let response ← match Lean.Json.parse request with
        | .error e => pure (Lean.Json.mkObj [("error", Lean.Json.str s!"invalid JSON: {e}")])
        | .ok j => s.handle j
      let stdout ← IO.getStdout
      stdout.putStrLn response.compress
      stdout.flush
      loop s

/-- A known dataset: its description, and where and with what each backend serves it. -/
structure Dataset where
  name : String
  database : Database
  sqlite : SQLite.Registrations
  /-- The default SQLite file -/
  sqlitePath : String
  postgres : PostgreSQL.Registrations
  /-- The PostgreSQL schema holding the dataset -/
  schema : String

/-- The known datasets (CLI-01). -/
def datasets : List Dataset :=
  [ { name := "graphs-small", database := GraphsSmallDB.database,
      sqlite := { const := SQLite.Constants.graphsSmall, function := SQLite.Functions.graphsSmall },
      sqlitePath := "../data/graphs-small.db",
      postgres := { const := PostgreSQL.Constants.graphsSmall,
                    function := PostgreSQL.Functions.graphsSmall },
      schema := "graphs_small" },
    { name := "sym-ob-small", database := SymObSmallDB.database,
      sqlite := { const := SQLite.Constants.symObSmall, function := SQLite.Functions.symObSmall },
      sqlitePath := "../data/sym-ob-small.db",
      postgres := { const := PostgreSQL.Constants.symObSmall,
                    function := PostgreSQL.Functions.symObSmall },
      schema := "sym_ob_small" } ]

inductive BackendChoice where
  | sqlite
  | postgres
deriving BEq

/-- The command line, parsed. -/
structure Config where
  positional : Array String := #[]
  backend : Option BackendChoice := none
  connection : Option String := none

def usage : String :=
  "usage: mathql [dataset] [sqlite-path]\n       \
   mathql [dataset] --backend postgres [--connection CONNINFO]\n\
   datasets: " ++ ", ".intercalate (datasets.map (·.name))

/-- Parse the arguments, rejecting unknown, repeated or valueless options. -/
def parseArgs : List String → Config → Except String Config
  | [], c => return c
  | "--backend" :: v :: rest, c => do
    if c.backend.isSome then throw "--backend given twice"
    let b ← match v with
      | "sqlite" => pure BackendChoice.sqlite
      | "postgres" => pure BackendChoice.postgres
      | _ => throw s!"unknown backend '{v}'; expected sqlite or postgres"
    parseArgs rest { c with backend := some b }
  | "--connection" :: v :: rest, c => do
    if c.connection.isSome then throw "--connection given twice"
    parseArgs rest { c with connection := some v }
  | ["--backend"], _ | ["--connection"], _ => throw "option needs a value"
  | a :: rest, c =>
    if a.startsWith "-" then throw s!"unknown option '{a}'"
    else parseArgs rest { c with positional := c.positional.push a }

/-- Open the session the command line selects. Failures are thrown, as startup errors. -/
def openSession (args : List String) : IO Session := do
  let c ← IO.ofExcept (parseArgs args {})
  if c.positional.size > 2 then throw <| IO.userError "too many arguments"
  let name := c.positional[0]?.getD "graphs-small"
  let some d := datasets.find? (·.name == name)
    | throw <| IO.userError s!"unknown dataset '{name}'"
  match c.backend.getD .sqlite with
  | .sqlite =>
    if c.connection.isSome then throw <| IO.userError "--connection applies to --backend postgres only"
    let path : String := c.positional[1]?.getD d.sqlitePath
    Session.openSQLite path d.database d.sqlite
  | .postgres =>
    if c.positional.size > 1 then
      throw <| IO.userError "a SQLite path cannot be used with --backend postgres"
    -- libpq reads PG* variables and its default files; --connection's values override them.
    Session.openPostgres (c.connection.getD "") d.database d.schema d.postgres

def main (args : List String) : IO UInt32 := do
  match ← (openSession args).toBaseIO with
  | .error e =>
    IO.eprintln s!"mathql: {e}"
    IO.eprintln usage
    return 1
  | .ok s =>
    loop s
    return 0
