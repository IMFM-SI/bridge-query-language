import Postgres
import Lean.Data.Json

/-! TEMPORARY: live checks for the PostgreSQL backend (M3), run against the development server
of `docker/postgres/compose.yaml` with `docker/postgres/fixtures.sql` loaded, and the dataset
files in `../data`. Not a test harness: test layout is undecided. Run from `MathQL/`,
after `lake build`:

    lake exe pgtest

It drives the built `mathql` executable as a subprocess, as a client would, and talks to the
server directly only to check the reader role. Prints one line per check; exits nonzero on any
failure. -/



initialize failures : IO.Ref Nat ← IO.mkRef 0

def check (name : String) (ok : Bool) (detail : String := "") : IO Unit := do
  unless ok do failures.modify (· + 1)
  IO.println s!"{if ok then "PASS" else "FAIL"} {name}{if detail.isEmpty || ok then "" else s!" — {detail}"}"

/-- The libpq settings of the development server's read-only role. -/
def readerEnv : Array (String × Option String) :=
  #[("PGHOST", some "localhost"), ("PGPORT", some "55432"), ("PGUSER", some "mathql_reader"),
    ("PGPASSWORD", some "mathql_reader"), ("PGDATABASE", some "mathql"),
    ("PGCONNECT_TIMEOUT", some "5"), ("PGSERVICE", none), ("PGOPTIONS", none)]

def describeReq : String := "{\"describe\": true}"

structure Outcome where
  code : UInt32
  stdout : List String
  stderr : String

/-- Run `mathql args` with `env` overriding the reader settings, feeding it `input` lines. -/
def mathql (args : List String) (input : List String := []) (env : Array (String × Option String) := #[]) :
    IO Outcome := do
  let child ← IO.Process.spawn {
    cmd := ".lake/build/bin/mathql", args := args.toArray, env := readerEnv ++ env,
    stdin := .piped, stdout := .piped, stderr := .piped }
  let (stdin, child) ← child.takeStdin
  for l in input do stdin.putStrLn l
  stdin.flush
  let out ← IO.asTask child.stdout.readToEnd
  let err ← child.stderr.readToEnd
  let out ← IO.ofExcept out.get
  let code ← child.wait
  return { code, stdout := (out.splitOn "\n").filter (!·.isEmpty), stderr := err }

def has (s t : String) : Bool := t.isEmpty || (s.splitOn t).length > 1

/-- A startup failure: nonzero exit, nothing on stdout, a diagnostic on stderr. -/
def startupFails (name : String) (args : List String) (env : Array (String × Option String) := #[])
    (mentions : String := "") : IO Unit := do
  let o ← mathql args [describeReq] env
  check s!"startup fails: {name}"
    (o.code != 0 && o.stdout.isEmpty && !o.stderr.isEmpty && has o.stderr mentions)
    s!"exit {o.code}, stdout {o.stdout}, stderr {o.stderr.trimAscii}"

/-- Send each request line to one `mathql` process; test each response with its predicate. -/
def session (name : String) (args : List String) (cases : List (String × String × (Lean.Json → Bool))) :
    IO Unit := do
  let o ← mathql args (cases.map (·.2.1))
  check s!"{name}: process exits 0 after {cases.length} requests" (o.code == 0)
    s!"exit {o.code}, stderr {o.stderr}"
  check s!"{name}: one response per request" (o.stdout.length == cases.length) s!"{o.stdout.length}"
  for ((label, _, ok), line) in cases.zip o.stdout do
    match Lean.Json.parse line with
    | .ok g => check s!"{name}: {label}" (ok g) s!"got {g.compress}"
    | .error e => check s!"{name}: {label}" false s!"unparsable response {line}: {e}"

def pg : List String := ["--backend", "postgres"]

def int (n : Int) : Lean.Json := .num n

/-- The response holding exactly one row, `kvs`. -/
def row1 (kvs : List (String × Lean.Json)) : Lean.Json → Bool :=
  (· == json% {"rows": [$(Lean.Json.arr (kvs.map fun (k, v) => Lean.Json.arr #[.str k, v]).toArray)]})

def is (j : Lean.Json) : Lean.Json → Bool := (· == j)

def errIs (msg : String) : Lean.Json → Bool := (· == json% {"error": $(msg)})

def errStarts (pre : String) : Lean.Json → Bool := fun j =>
  match j.getObjValAs? String "error" with
  | .ok m => m.startsWith pre
  | .error _ => false

/-- A query request line. -/
def q (domains : List (String × String)) (output : List (String × String))
    (rest : List (String × Lean.Json) := []) : String :=
  let pairs := fun (l : List (String × String)) =>
    Lean.Json.arr (l.map fun (a, b) => Lean.Json.arr #[.str a, .str b]).toArray
  (Lean.Json.mkObj ([("domains", pairs domains), ("output", pairs output)] ++ rest)).compress

/-- A MathQL string literal for `s`. -/
def lit (s : String) : String := "'" ++ s.replace "'" "''" ++ "'"

def main : IO UInt32 := do
  -- CLI-01: legacy forms keep working on SQLite; PostgreSQL serves both datasets.
  for (name, args) in [("no arguments (graphs-small, default file)", ([] : List String)),
                       ("dataset only", ["sym-ob-small"]),
                       ("dataset and SQLite path", ["graphs-small", "../data/graphs-small.db"]),
                       ("explicit --backend sqlite", ["sym-ob-small", "--backend", "sqlite"]),
                       ("graphs-small on PostgreSQL", ["graphs-small"] ++ pg),
                       ("sym-ob-small on PostgreSQL", ["sym-ob-small"] ++ pg),
                       ("--backend before the dataset", pg ++ ["sym-ob-small"])] do
    let o ← mathql args [describeReq]
    let ok := o.code == 0 && o.stdout.length == 1 &&
      ((Lean.Json.parse o.stdout[0]!).toOption.map (·.getObjValD "constants" == json% [])).getD false
    check s!"starts and describes: {name}" ok s!"exit {o.code}, stderr {o.stderr.trimAscii}"

  -- CLI-01, RUN-02: configuration errors.
  startupFails "unknown dataset" ["no-such"] (mentions := "unknown dataset")
  startupFails "unknown option" ["graphs-small", "--verbose"] (mentions := "unknown option")
  startupFails "unknown backend" ["--backend", "mysql"] (mentions := "unknown backend")
  startupFails "option without value" ["graphs-small", "--backend"] (mentions := "needs a value")
  startupFails "repeated option" (pg ++ pg) (mentions := "twice")
  startupFails "SQLite path with PostgreSQL" (["graphs-small", "../data/graphs-small.db"] ++ pg)
    (mentions := "SQLite path")
  startupFails "--connection with SQLite" ["graphs-small", "--connection", "port=55432"]
    (mentions := "--connection")
  startupFails "too many arguments" ["graphs-small", "a.db", "b"] (mentions := "too many")
  startupFails "missing SQLite file" ["graphs-small", "/nonexistent/x.db"]

  -- CLI-02, RUN-02: libpq environment, --connection overriding it, connection failures.
  startupFails "unreachable server (PGPORT)" pg #[("PGPORT", some "1")]
  startupFails "wrong password" pg #[("PGPASSWORD", some "wrong")] (mentions := "password")
  let o ← mathql (pg ++ ["--connection", "port=55432"]) [describeReq] #[("PGPORT", some "1")]
  check "--connection overrides PGPORT from the environment" (o.code == 0 && o.stdout.length == 1)
    s!"exit {o.code}, stderr {o.stderr.trimAscii}"
  -- RUN-02, RUN-03: missing objects are a startup error; no fallback to public or SQLite.
  startupFails "dataset schema absent (database postgres)" (pg ++ ["--connection", "dbname=postgres"])
    (mentions := "missing: table graphs_small.graph")

  -- Execution on graphs-small (fixtures: every graph on up to 5 vertices, and three on 8).
  let max := "9223372036854775807"
  let tricky := "it's \"q\" \\ back\\slash, ünïcødé ✓ 🙂"
  session "graphs-small" (["graphs-small"] ++ pg) [
    ("bool, int, string, NULL and jsonb values",
      q [("g", "Graph")] [("id", "id(g)"), ("n", "g.num_vertices"), ("t", "g.is_tree"),
                          ("gi", "g.girth"), ("ds", "g.degree_sequence")]
        [("condition", .str "g.graph6 == 'A_'")],
      row1 [("id", .str "A_"), ("n", int 2), ("t", .bool true), ("gi", .null), ("ds", json% [1, 1])]),
    ("bigint maximum and minimum exact",
      q [] [("a", max), ("b", "-" ++ max ++ " - 1")],
      row1 [("a", int 9223372036854775807), ("b", int (-9223372036854775808))]),
    ("bigint overflow is a query error",
      q [] [("a", max ++ " + 1")], errIs "bigint out of range (SQLSTATE 22003)"),
    ("valid request after a query error", q [] [("a", "1")], row1 [("a", int 1)]),
    ("signed division truncates; postprocessing agrees",
      q [] [("a", "-7 / 2"), ("b", "7 / -2"), ("c", "-7 / -2")]
        [("postprocess", json% [["p", "a * 2 / 3"]])],
      row1 [("a", int (-3)), ("b", int (-3)), ("c", int 3), ("p", int (-2))]),
    ("division by zero is a query error (CORE-03)",
      q [] [("v", "1 / 0")], errIs "division by zero (SQLSTATE 22012)"),
    ("division by zero inside a list is a query error, not a null element",
      q [] [("v", "[1 / 0, 1]")], errIs "division by zero (SQLSTATE 22012)"),
    ("quotes, backslashes and Unicode round-trip through bound values",
      q [] [("s", lit tricky)] [("condition", .str s!"{lit tricky} == {lit tricky}")],
      row1 [("s", .str tricky)]),
    ("no domains, no output", q [] [], is (json% {"rows": [[]]})),
    ("no output over a domain: one empty row per match",
      q [("g", "Graph")] [] [("condition", .str "g.num_vertices == 2")], is (json% {"rows": [[], []]})),
    ("missing object: fields NULL, id undefined",
      q [] [("n", "Graph['nope'].num_edges"), ("d", "defined id(Graph['nope'])"),
            ("u", "undefined Graph['nope'].girth")],
      row1 [("n", .null), ("d", .bool false), ("u", .bool true)]),
    ("single-column id and a repeated lookup",
      q [] [("e", "Graph['D~{'].num_edges + Graph['D~{'].num_vertices"), ("i", "id(Graph['D~{'])")],
      row1 [("e", int 15), ("i", .str "D~{")]),
    ("multiple base domains, with a lookup keyed by a base domain",
      q [("g", "Graph"), ("h", "Graph")] [("a", "id(g)"), ("b", "id(h)"), ("e", "Graph[id(h)].num_edges")]
        [("condition", .str "g.num_vertices == 2 && h.num_vertices == 2 && g.num_edges < h.num_edges")],
      row1 [("a", .str "A?"), ("b", .str "A_"), ("e", int 1)]),
    ("outputs named like a column and an alias, sorted inside an expression",
      q [("g", "Graph")] [("num_edges", "g.num_edges"), ("c1", "id(g)")]
        [("condition", .str "g.num_vertices <= 2"), ("order", json% [["0 - num_edges", "asc"]]), ("limit", 1)],
      row1 [("num_edges", int 1), ("c1", .str "A_")]),
    ("the dataset schema, not the public decoy",
      q [("g", "Graph")] [("n", "g.num_vertices")] [("condition", .str "g.graph6 == 'DECOY'")],
      is (json% {"rows": []})),
    ("all fixture rows, none from elsewhere",
      q [] [("n", "Graph['G~~~~{'].num_edges")], row1 [("n", int 28)]),
    ("malformed JSON is an error response", "{not json", errStarts "invalid JSON"),
    ("checking error is an error response",
      q [("g", "Graph")] [("b", "g.bogus")], errIs "domain Graph does not have a field bogus"),
    ("valid request after other errors", q [] [("a", "'ok'")], row1 [("a", .str "ok")]) ]

  -- Execution on sym-ob-small: two-hop traversal, collections, booleans.
  session "sym-ob-small" (["sym-ob-small"] ++ pg) [
    ("two-hop traversal, jsonb and boolean columns, a projection in arithmetic",
      q [("m", "Maniplex")] [("id", "id(m)"), ("s", "m.schlafli_symbol"), ("o", "m.orientable"),
                            ("v", "m.skeleton.graph.num_vertices"), ("p", "m.schlafli_symbol.1 * 10")]
        [("order", json% [["id", "asc"]]), ("limit", 1)],
      row1 [("id", int 98692), ("s", json% [2, 2, 2]), ("o", .bool true), ("v", int 2), ("p", int 20)]),
    ("a foreign key to the graph",
      q [("r", "GraphExternalReference")] [("n", "r.graph.num_vertices")]
        [("condition", .str "r.source == 'nope'")],
      is (json% {"rows": []})) ]

  -- RUN-01: the role cannot write, even when the session asks to.
  let conn ← Postgres.open "host=localhost port=55432 user=mathql_reader password=mathql_reader dbname=mathql"
  let writes ← try
      Postgres.execScript conn "SET default_transaction_read_only = off"
      Postgres.execScript conn "CREATE TABLE graphs_small.should_not_exist (i int)"
      pure "write succeeded"
    catch e => pure (toString e)
  check "reader role cannot create tables (privileges, not only read-only mode)"
    (has writes "42501") writes

  let f ← failures.get
  IO.println s!"{f} failure(s)"
  return if f == 0 then 0 else 1
