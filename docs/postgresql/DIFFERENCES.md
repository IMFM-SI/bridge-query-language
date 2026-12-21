# Backend differences

This file records concrete examples and verification evidence for [DESIGN.md](DESIGN.md), especially CORE-03 and TYPE-03. It does not define a second implementation plan. Differences are expected, not defects to normalize; shared postprocessing remains independent.

Status: the decisions below are settled requirements. SQLite compilation and postprocessing behavior were inspected in the current Lean sources; PostgreSQL integration tests have not yet been run. Add tested versions and test references as implementation proceeds.

## Division by zero

Minimal request:

```json
{"domains": [], "output": [["value", "1 / 0"]]}
```

| Execution context | Required behavior |
| --- | --- |
| SQLite SQL | Preserve existing native division: the cell is NULL and decodes to JSON `null`. |
| PostgreSQL SQL | Native division raises an error; return an error response for the query, not a row with a substituted null. |
| Lean postprocessing | Preserve the existing interpreter: division by zero fails evaluation, and `evalPostprocess` converts that entry's failure to JSON `null`. |

Do not wrap PostgreSQL division in `NULLIF` or catch its error to manufacture a value. A valid request following a failed SQL query must still work.

Executed 2026-11-09 through `mathql` (`lake exe sqlitetest` for SQLite, `lake exe pgtest` for PostgreSQL 17.11): SQLite returns `{"rows": [[["value", null]]]}`; PostgreSQL returns `{"error": "division by zero (SQLSTATE 22012)"}`, also for `[1 / 0, 1]`, and the next request succeeds. Signed division agrees on both backends and in postprocessing (`-7 / 2` is `-3`). On PostgreSQL, `9223372036854775807 + 1` is `{"error": "bigint out of range (SQLSTATE 22003)"}`.

## Comparisons of lists and products

Minimal request:

```json
{"domains": [], "output": [["greater", "[2, 2] > [2, 10]"]]}
```

| Execution context | Comparison | Expected value in this example |
| --- | --- | --- |
| SQLite SQL | Existing canonical JSON-text comparison | `true` |
| PostgreSQL SQL | Native JSONB comparison (equal-length arrays compare elements) | `false` |
| Lean postprocessing | Existing comparison of compressed JSON text | `true` |

Use the DBMS's comparison operators for equality and ordering on its chosen representation. All PostgreSQL lists and products use native JSONB comparison, including nested collections. Do not cast them to text for comparison or introduce custom elementwise helpers to make either backend agree with the other.

JSONB arrays compare length first, then elements for equal lengths. For example, `[9] < [1, 2]` is expected to be `true` under JSONB ordering, whereas SQLite JSON-text ordering gives `false`. This also differs from native PostgreSQL SQL-array ordering. Use JSONB behavior as-is; do not emulate SQL arrays. See [PostgreSQL JSONB ordering](https://www.postgresql.org/docs/current/datatype-json.html#JSON-INDEXING). These expectations still need integration tests.

Store an absent whole collection as SQL NULL, a present empty collection as `[]`, and an absent component as JSON null inside its array. On projection, convert a JSON null component back to SQL NULL so MathQL presence tests see absence. This conversion does not alter native comparisons of whole JSONB collections.

## Booleans nested in lists and products

Minimal request:

```json
{"domains": [], "output": [["top", "true"], ["lst", "[true, false]"], ["tup", "(true, 3)"]], "postprocess": [["p0", "tup.0"]]}
```

| Execution context | `top` | `lst` | `tup` | `p0` (type `bool`) |
| --- | --- | --- | --- | --- |
| SQLite SQL, then postprocessing | `true` | `[1, 0]` | `[1, 3]` | `1` |
| PostgreSQL SQL (TYPE-02 construction) | `true` | `[true, false]` | `[true, 3]` | `true` expected |

SQLite has no boolean type: `json_array` stores `1`/`0`, and `decodeCell` (`MathQL/MathQL/SQLite/Execute.lean`) returns list and product JSON unchanged, converting only top-level booleans. The wrong value then reaches postprocessing. JSONB stores booleans natively.

Evidence, 2026-10-30:

- SQLite: executed. `lake build mathql` at `b276a5e` (bundled SQLite 3.51.1), request above through `mathql graphs-small` against an empty database file. Response: `{"rows":[[["top",true],["lst",[1,0]],["tup",[1,3]],["p0",1]]]}`.
- PostgreSQL: executed SQL only, not through MathQL. PostgreSQL 17.11 (`postgres:17` container) via `psql`. `to_jsonb(ARRAY[to_jsonb(TRUE), to_jsonb(FALSE)]::jsonb[])` gave `[true, false]`, `to_jsonb(ARRAY[to_jsonb(TRUE), to_jsonb(3::bigint)]::jsonb[])` gave `[true, 3]`, and `(… ->> 0)::boolean` gave `t`. The `p0` value depends on the Lean decoder and is unverified until M4.

`HANDOFF.md` records the SQLite behavior as a bug whose fix is decided but not done. Until it is fixed, treat this as a recorded difference and do not alter PostgreSQL to emit `1`/`0`. If the SQLite fix lands, replace this section with the new SQLite outcome.

## Postprocessing is independent

SQL evaluation and Lean postprocessing do not have to agree on arithmetic, structured comparisons or error propagation. In particular, **SQLite already differs from postprocessing** for a division-by-zero expression inside a list or tuple. Preserve this difference.

Minimal SQLite request evaluating the same expression in both stages:

```json
{"domains": [], "output": [["sql_value", "[1 / 0, 1]"]], "postprocess": [["post_value", "[1 / 0, 1]"]]}
```

Response from the current implementation, executed by `lake exe sqlitetest` (`MathQL/SQLiteTest.lean`, "division by zero inside a list") and through `mathql`:

```json
{"rows": [[["sql_value", [null, 1]], ["post_value", null]]]}
```

The tuple expression `(1 / 0, 1)` has the same distinction: SQLite returns `[null, 1]`, while the whole postprocessing entry becomes `null`.

Code evidence:

- `MathQL/MathQL/SQLite/Compile.lean`, `compileExpr`: both `.list` and `.tuple` compile to `.jsonArray`; division compiles to the ordinary binary operator.
- `MathQL/MathQL/SQLite/SQLExpr.lean`, `renderBinop` and `renderExpr`: this produces `json_array((1 / 0), 1)`. SQLite's division returns SQL NULL, and `json_array` retains it as a null element alongside `1`.
- `MathQL/MathQL/SQLite/Execute.lean`, `decodeCell`: parses the resulting JSON text, preserving `[null, 1]`.
- `MathQL/MathQL/Postprocess.lean`: `evalBinaryOp` throws on a zero divisor. The `.list` and `.tuple` branches of `evalPostExpr` use `mapM`, so that error aborts evaluation of the entire collection. `evalPostprocess` then converts the failed entry to JSON `null`; it does not catch errors separately for each element.

This is an evaluation-error distinction, not a rule that every collection containing a null collapses. A previously decoded null used as an element can remain a null element when no evaluation error is raised. PostgreSQL SQL division by zero still raises a query error under the separate decision above. No changes to postprocessing or agreement between SQL and postprocessing are required.

## Volatile functions in compound sort keys

Known behavior to be aware of, not a requirement. Inside a larger sort expression, PostgreSQL cannot refer to an output alias, so its compiler repeats the output's expression (SQL-02) and a function in it runs again for the sort key. SQLite refers to the alias (`ORDER BY (c3 + 0)`) and evaluates once. With a `VOLATILE` function the PostgreSQL rows are then sorted by values other than the ones they show. `IMMUTABLE` and `STABLE` functions are unaffected.

Minimal request, given a registered function `noise` whose result changes between calls:

```json
{"domains": [["g", "Graph"]], "output": [["r", "noise(g.num_vertices)"]], "condition": "g.num_vertices == 5", "order": [["r + 0", "asc"]], "limit": 8}
```

Executed 2026-12-21 on PostgreSQL 17.11 with a temporary registration of `graphs_small.noise(x bigint)` = `x * 1000 + floor(random() * 1000)`, declared `VOLATILE`, since removed. Sorting by the bare output `r` returned ascending values; sorting by `r + 0` returned `5663, 5465, 5317, 5521, 5167, 5307, 5036, 5246`. No dataset registers a function, so no current query can reach this. A possible fix, computing each output once (for example in a `LATERAL` subquery) and sorting on that value, is deferred.

## Text collation

SQLite compares text bytewise (`BINARY`), which for UTF-8 is Unicode code-point order. PostgreSQL compares text, and strings inside `jsonb`, by the database's default collation. The development database (`docker/postgres/compose.yaml`) is created with PostgreSQL's builtin provider and locale `C.UTF-8` (`POSTGRES_INITDB_ARGS`, decided 2026-12-21), which is also code-point order and does not depend on the host's C library. On it, text orders and comparisons match SQLite.

Executed 2026-12-21 on PostgreSQL 17.11 with `datlocprovider = b`, `datlocale = C.UTF-8`, encoding `UTF8`: graph6 ids on 3 vertices sort `B?`, `BO`, `BW`, `Bw` on both backends; `'B' < 'a'` is `true` and `'Bw' < 'BW'` is `false` on both; `'é' > 'z'` and `'🙂' > 'é'` are `true` on PostgreSQL, as code-point order requires.

**Disclaimer.** This holds only for a database created with this locale. `mathql` uses whatever database libpq selects (CLI-02) and does not check or change its collation; MathQL adds no `COLLATE` to queries. On a database created with another collation, for example `en_US.utf8` under glibc, case and punctuation are weighted differently: graph6 ids, other text and strings inside lists and products may sort and compare differently from SQLite. Before this decision the development database reported `en_US.utf8` with the libc provider and matched SQLite only because its Alpine image uses musl, whose collation is byte order. Setup for other servers (M5) should create the database the same way, e.g. `CREATE DATABASE mathql TEMPLATE template0 ENCODING 'UTF8' LOCALE_PROVIDER builtin BUILTIN_LOCALE 'C.UTF-8' LOCALE 'C.UTF-8'` (PostgreSQL 17 or later).

## Additional differences to verify

As implementation proceeds, add minimal queries, actual outcomes, tested versions and test references for null sort order, integer range/overflow, text collation, JSONB projection and presence tests, and nested collection comparisons. Keep untested expectations clearly distinguished from executed regression results.

Driver-level evidence only, 2026-11-09, PostgreSQL 17.11, `MathQL/PgProbe.lean` (hand-written SQL, not compiled MathQL): `SELECT 1::bigint / 0` fails with SQLSTATE `22012`; `SELECT $1::bigint + 1` with the bigint maximum fails with `22003`; `(value ->> i)::bigint`, `(value ->> i)::boolean`, `->>` and `NULLIF(value -> i, 'null'::jsonb)` project as TYPE-03 describes. The MathQL-level cases above remain unexecuted on PostgreSQL.
