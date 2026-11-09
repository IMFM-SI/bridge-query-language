import MathQL.Database
import Postgres

/-! Startup metadata on PostgreSQL: the physical columns of the selected schema, a check that
every table and column the dataset uses exists there, and the alias predicate built from the
column names (RUN-03). Registered functions are not checked here: as on SQLite, a missing one
fails the query that calls it. Queries bind their values. -/

namespace MathQL.PostgreSQL

/-- Every `(table, column)` of the schema `dbSchema` visible to the session. -/
def schemaColumns (conn : Postgres.Conn) (dbSchema : String) : IO (List (String × String)) := do
  let stmt ← Postgres.prepare conn
    "SELECT table_name::text, column_name::text FROM information_schema.columns \
     WHERE table_schema = $1"
  stmt.bindText 1 dbSchema
  let mut acc := #[]
  while (← stmt.step) do
    acc := acc.push ((← stmt.columnText 0), (← stmt.columnText 1))
  return acc.toList

/-- Check that the tables and columns `D` uses exist in `dbSchema`, throwing
one error that names every missing object; otherwise return the alias predicate: a name is a
safe alias when no column of the schema has that name. -/
def checkSchema (conn : Postgres.Conn) (dbSchema : String) (D : Database) :
    IO (String → Bool) := do
  let cols ← schemaColumns conn dbSchema
  let has := fun (t c : String) => cols.contains (t, c)
  let hasTable := fun (t : String) => cols.any (·.1 == t)
  let mut missing : Array String := #[]
  for (_, sch) in D.domain do
    if !hasTable sch.table then
      missing := missing.push s!"table {dbSchema}.{sch.table}"
    else
      for (_, c) in sch.column do
        unless has sch.table c.column do missing := missing.push s!"column {dbSchema}.{sch.table}.{c.column}"
      for (_, fk) in sch.foreignKey do
        for (c, c') in fk.column do
          unless has sch.table c do missing := missing.push s!"column {dbSchema}.{sch.table}.{c}"
          match D.domain.lookup fk.domain with
          | some target =>
            unless has target.table c' do
              missing := missing.push s!"column {dbSchema}.{target.table}.{c'}"
          | none => missing := missing.push s!"domain {fk.domain}"
  unless missing.isEmpty do
    throw <| IO.userError s!"PostgreSQL schema {dbSchema} is missing: {", ".intercalate missing.toList}"
  let names := cols.map (·.2)
  return fun s => !names.contains s

end MathQL.PostgreSQL
