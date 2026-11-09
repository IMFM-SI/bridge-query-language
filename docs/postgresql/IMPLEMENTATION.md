# PostgreSQL backend implementation and acceptance

Implement [DESIGN.md](DESIGN.md) using the ownership in [ARCHITECTURE.md](ARCHITECTURE.md). Each milestone must leave the package buildable. Requirement references below identify what to verify, not alternative definitions of the requirements.

At each handoff, report changed files, requirement IDs covered, exact commands/results and remaining questions. Distinguish pure tests, SQLite execution tests, PostgreSQL execution tests and importer tests. A test requiring unavailable services or data is unverified, not passed. Record tested versions and concrete backend outcomes in DIFFERENCES.

Keep verification proportional to the changes. Existing tests may satisfy acceptance checks; one focused case may cover several requirements. Reuse passing evidence when the tested code and dependencies have not changed. No separate test framework, benchmark suite or exhaustive combination of all cases is required.

## M1 — Verify the PostgreSQL driver works for MathQL's needs

References: CORE-01, CORE-02, DEP-01.

Read current Main, Database, Compile, SQLExpr, SQL, Execute, Column and the checker before refactoring. Baseline observations at `076d954` include SQLite-specific booleans/JSON operations, `Database.const` containing SQL expressions, and postprocessing inside Execute. Verify rather than assuming these observations still hold. `Test.lean` has mainly compile-time `#guard` checks and a no-op main in that baseline; `lake exe test` alone is not live database coverage.

Acceptance:

- [x] Run `lake build` and `lake exe test` from `MathQL/`; record baseline failures before changes.
- [x] Pin and build a compatible driver without changing Lean or removing SQLite.
- [x] Demonstrate a bound query and correct scalar, null and JSONB decoding into `Lean.Json`, preserving integers exactly across the PostgreSQL `bigint` range.
- [x] Demonstrate that a valid query succeeds after a failed query and that results/connections are released. Use the driver's normal execution mode; explicit transactions are not required for this check.
- [x] Record tested Lean/driver/PostgreSQL versions and the build setup (see DEP-01). If the driver checks fail, report it before proceeding with full integration.

Evidence, 2026-11-09:

- Baseline before changes: `lake build` succeeded (140 jobs); `lake exe test` exited 0. No failures. Both still pass with the driver required, because no default target imports `Postgres`.
- Driver: leanpostgres `v0.8.1` (`7077523`), with its dependency lean-json `v0.3.1` (`ac33b33`), pinned in `MathQL/lake-manifest.json`. leansqlite and `leanprover/lean4:v4.35.0-rc2` are unchanged. `lake update` rewrites `lean-toolchain` to the driver's `v4.35.0`; that change was reverted, and must be reverted again after any future `lake update`.
- Build setup: libpq 16.15 found via `pkg-config`, no extra environment variables. `lake build Postgres`, `lake build` and `lake exe test` succeed.
- Server: PostgreSQL 17.11 (`postgres:17-alpine`) from the temporary `docker/postgres/compose.yaml`, reached at `localhost:55432`.
- Checks: the temporary executable `MathQL/PgProbe.lean` (`lake exe pgprobe`, not a default target; command in its header) passed 21 of 21. It covers bound bigint/text/boolean parameters including quotes, backslashes and Unicode; bigint minimum and maximum exact through text decoding and `columnInt64`; overflow as SQLSTATE `22003`; SQL NULL versus JSONB `null`; nested JSONB with empty arrays, nulls, booleans, strings and bigint extremes decoded through `Lean.Json.parse`; bound `$1::jsonb` versus `to_jsonb(text)`; the TYPE-02 constructor and TYPE-03 projections; division by zero (`22012`), syntax (`42601`) and missing-table (`42P01`) errors each followed by a successful query on the same connection in autocommit mode; a dropped connection disappearing from `pg_stat_activity`; and RSS staying flat (74952 kB → 74172 kB) over 500 one-megabyte results.

## M2 — Separate SQLite from shared code

References: CORE-01, CORE-02, CONST-01, FUNC-01, FUNC-02, API-01, API-02, API-03.

Acceptance:

- [x] Move SQLite modules and extract Postprocess following ARCHITECTURE; no shared frontend/metadata/postprocessor imports a backend or driver.
- [x] Keep shared Expr/Query representations unchanged. Adapt checker inputs for selected registrations without adding per-expression annotations or changing SQLite/postprocessing type handling.
- [x] Select registrations before checking and derive matching function signatures/bindings from one registration set.
- [x] Move constants and SQL functions into SQLite's registrations; confirm shared dataset descriptions no longer contain either. Unavailable or wrongly applied functions still fail checking. Preserve separate postprocessing functions.
- [x] Verify `describe` preserves existing fields and lists only the selected backend's constants.
- [x] Preserve existing guards, legacy CLI behavior and actual SQLite execution results, including the division/postprocessing examples in DIFFERENCES.
- [x] Run `lake build`, `lake exe test` and `lake exe sqlitetest`; add explicit execution checks, in the temporary `MathQL/SQLiteTest.lean`, rather than relabeling compile-time guards as integration tests.

Evidence, 2026-11-09:

- Layout: `Compile`, `SQLExpr`, `SQL`, `Column` moved to `MathQL/MathQL/SQLite/` (namespace `MathQL.SQLite`, SQL AST in `MathQL.SQLite.SQL`). `Execute` split into `SQLite/Execute.lean` (compile, run, decode, returning ordered rows) and `Postprocess.lean` (the interpreter, definitions unchanged). SQLite column discovery moved from `Main` to `SQLite/SchemaInfo.lean`. New: `SQLite/Constants.lean`, `SQLite/Functions.lean` (per-dataset lists, all empty), and `Backend.lean` (`Session`: dataset, selected signatures, executor; shared postprocessing and response). `Main` keeps the CLI, the dataset registry and the request loop. No forwarding modules.
- Registrations: `Database` no longer has `const` or `sqlFunction`. A shared `Signatures` (names and MathQL types) is what `checkQuery D sig` and `describe` take; `SQLite.Registrations` holds constants with their `SQL.Expr` and functions with their SQL names, and `Registrations.signatures` derives the checker's view from the same lists. `Expr`, `Query`, the checker's rules and postprocessing are unchanged.
- Imports: of the shared modules under `MathQL/MathQL/`, only `Backend.lean` imports a backend or driver.
- Guards: all existing `#guard`s pass unchanged apart from passing the registrations. New guards: a registered constant checks and compiles to its SQL expression; without the registration the name is unknown; a function absent from the selected registrations fails checking; `describe` keeps its four fields and lists exactly the selected constants.
- Execution: `lake exe sqlitetest` (`MathQL/SQLiteTest.lean`, temporary, not a default target) runs 10 checks end to end on an in-memory SQLite database, through `Session.handle` as `mathql` does: the DIFFERENCES division, postprocessing-independence, list-comparison and nested-boolean requests; signed division in SQL and postprocessing; fields with order and limit; a NULL collection, a registered SQL function and a postprocessing function; a missing object; a checking error; and `describe`. All pass; it exits nonzero on a failure.
- CLI: the pre-refactor `mathql` binary and the new one gave byte-identical stdout, stderr and exit codes on 23 request lines (16 handwritten, including invalid JSON, a blank line and errors, plus the 7 `graphs-small` examples) against a synthetic `graphs-small`-shaped SQLite file, on `describe` against an empty `sym-ob-small` file, and for an unknown dataset name.
- Datasets: `data/graphs-small.db` was regenerated with the unmodified `python/generate_graphs.py` (nauty 2.8.8 `nauty-geng`, networkx 3.5); `data/sym-ob-small.db` was downloaded from the URL in its description (295 813 120 bytes). Both match their descriptions and the Lean schemas: every described table and column exists and every stored value decodes at its declared MathQL type; row counts, foreign keys, NULL patterns and the published statistics agree. For `graphs-small`, counts per vertex number match OEIS for all, connected, tree, forest, planar, bipartite, regular and Eulerian graphs, and Σ n!/|Aut G| equals the 2^C(n,2) labeled graphs for every n. Exceptions in the description, not the data: the six Schläfli symbols it names have 127–187 maniplexes each, not "≈ 90–123". The pre-refactor and new `mathql` gave identical output on every `describe` example of both datasets plus missing-object, two-hop traversal and postprocessing queries; none returned an error.
- Builds: `lake build`, `lake exe test` and `lake exe sqlitetest` pass, also on a case-sensitive filesystem; `lake build pgprobe` still builds.

## M3 — PostgreSQL configuration and scalar queries

References: CONST-01, FUNC-01, API-01, API-02, API-03, CLI-01, CLI-02, RUN-01, RUN-02, RUN-03, TYPE-01, TYPE-04, SQL-01, SQL-03.

Acceptance:

- [x] Implement dataset/backend selection and connection settings; test legacy forms, both datasets, unknown/conflicting options, libpq environment settings and `--connection` overriding them.
- [x] Verify the checker, compiler and `describe` use PostgreSQL's own constant and function registrations, with no fallback to SQLite's.
- [x] Implement PostgreSQL-local type helpers using the existing checked output/comparison types, metadata, selected registrations and operator rules. Pass expected types from enclosing expressions where needed; do not change shared Expr/Query or introduce a second checker.
- [x] Verify bool/int/string/null results, bigint boundary/overflow behavior, signed division, zero division and exact decoding. Inspect generated SQL to confirm already typed columns are used directly and casts are added only where needed, including bigint literal arithmetic and ambiguous parameters.
- [x] Verify quotes, backslashes and Unicode through bound values, plus separately quoted schema/object names.
- [x] Cover no domains/output, missing objects, single-column IDs, repeated joins, multiple base domains and alias collisions. Composite-ID coverage follows in M4 with collection support.
- [x] Confirm connection/metadata/configuration failures use stderr/nonzero exit; malformed JSON and query-stage failures produce JSON error responses. A valid request after a query error succeeds.
- [x] Confirm read-only operation and schema isolation; PostgreSQL does not fall back to SQLite or public.

Evidence, 2026-11-09, against PostgreSQL 17.11 from `docker/postgres/compose.yaml`:

- Decisions (user, 2026-11-09): from M3 `mathql` links the driver, so every build needs libpq, SQLite included. The container's `init/` creates the schemas `graphs_small` and `sym_ob_small` (owner `mathql`) and the role `mathql_reader` (USAGE on those schemas, SELECT on their tables, `default_transaction_read_only = on`). M3 runs on hand-made fixtures, `docker/postgres/fixtures.sql`, generated by `docker/postgres/make_fixtures.py` from real rows of `data/*.db` with TYPE-01 storage types: all 52 graphs on up to 5 vertices plus 3 on 8; 7 maniplexes with their 8 labelings, 7 graphs, 13 external references and the parameters row. A decoy `public.graph` exists to catch a fallback to `public`. The importer (M5) replaces the fixtures.
- Code: `MathQL/MathQL/PostgreSQL/` holds `SQLExpr` (AST: typed parameters, JSONB construction and component extraction per TYPE-02/TYPE-03, trusted literals for constants), `SQL` (SELECT with ordered parameters, CROSS JOIN before LEFT JOIN, aliased `(SELECT 1)`), `Compile` (registrations, `tyOf` type helper, compiler), `SchemaInfo`, `Execute`, `Constants`, `Functions` (both empty for both datasets). `Backend.Session.openPostgres` connects, sets `search_path = ''` and a read-only session, and checks every table, column and foreign-key column. Registered functions are not checked at startup: as on SQLite, a missing one fails the query that calls it (decided 2026-12-21). `Main` parses `--backend` and `--connection` (CLI-01, CLI-02) and exits 1 with a diagnostic on stderr for any startup failure (RUN-02); `Session.handle` turns any execution failure, on either backend, into that request's `{"error": …}`. Collections, projections and composite IDs are compiled too, but their verification is M4's.
- Types (API-02): literals are bound parameters cast where used (`$1::bigint`, `$2::text`, `$3::boolean`), so literal arithmetic is bigint and no parameter is ambiguous; columns are used without casts. `tyOf` recovers an expression's type from the checked query, the metadata, the registrations and `unaryTy`/`binaryTy`; it is needed only to choose a projection's extraction. Shared `Expr`, `Query` and the checker are unchanged.
- Pure checks (`lake exe test` build, `MathQL/Test.lean`): 19 new guards on rendered PostgreSQL SQL and parameters: literal arithmetic, column use, CROSS JOIN order, the aliased one-row source, join reuse, LEFT JOIN conditions on base tables, bare-alias and substituted sort keys, constant sort keys dropped, output shadowing a variable, aliases avoiding rejected names, separately quoted identifiers, the limit as a parameter, a schema-qualified function, native jsonb comparison, projection extraction, and a constant registered on PostgreSQL only (compiles there, unknown on SQLite, listed by `describe` for PostgreSQL only). The 10 SQLite execution checks still pass.
- Live checks (`lake exe pgtest`, `MathQL/PgTest.lean`, temporary, not a default target): 46 checks, all passing. They run the built `mathql` as a subprocess as `mathql_reader`: 7 legacy and new start-up forms; 11 startup failures (unknown dataset, option and backend, a missing value, a repeated option, a SQLite path with PostgreSQL, `--connection` with SQLite, too many arguments, a missing SQLite file, an unreachable server via `PGPORT`, a wrong password), each exit 1 with nothing on stdout; `--connection port=55432` overriding `PGPORT=1`; a missing dataset schema (`dbname=postgres`) failing at startup with `missing: table graphs_small.graph`; then 21 requests on two sessions: bool/int/string/NULL/jsonb values, bigint maximum and minimum exact, overflow as `bigint out of range (SQLSTATE 22003)`, signed division (and postprocessing), division by zero as `division by zero (SQLSTATE 22012)` also inside a list, quotes/backslashes/Unicode, no domains/no output, empty rows per match, a missing object, a single-column id with a repeated lookup, two base domains with a lookup keyed by one, outputs named like a column (`num_edges`) and like an alias (`c1`) sorted inside an expression, no rows from the `public` decoy, malformed JSON and a checking error as error responses, each followed by a valid request, and a two-hop traversal with jsonb and boolean columns on `sym-ob-small`. Finally the reader role fails to create a table even after turning read-only mode off (SQLSTATE 42501).
- SQLite regression: the pre-refactor binary and the new one gave identical stdout and exit codes on 46 requests (every `describe` example plus the DIFFERENCES requests, invalid JSON and a checking error) over the real `graphs-small.db` and `sym-ob-small.db` and the synthetic file. Behavior deliberately changed by RUN-02: an unknown dataset or unopenable file now exits 1, and an execution error is an error response instead of ending the process.
- Docs (moved forward from M6 so M4 starts from a correct spec): `LANGUAGE.md` describes both backends: division by zero per evaluator, list and product comparison as each backend's native comparison, the two JSON realizations, and the backend module layout.

## M4 — Collections and sorting

References: CORE-03, API-02, TYPE-01, TYPE-02, TYPE-03, TYPE-04, SQL-01, SQL-02.

Acceptance:

- [ ] Cover every expression/operator using PostgreSQL-local type handling: empty/nested lists receiving expected types, product projection in arithmetic/function arguments/comparisons, object-key arguments and selected-backend constant types. Verify output references and sorting substitutions preserve the correct type context and identifier meaning.
- [ ] Check that integer/boolean JSONB projections receive necessary conversions, text projections use text extraction, and collection projections preserve JSONB with TYPE-03 null handling. Verify these cases without adding shared per-expression annotations or changing SQLite behavior.
- [ ] On PostgreSQL, cover empty and one-element lists/products, plus a collection with more than 100 elements to catch variadic-constructor limits. Verify lengths, order, types and nesting using representative cases without chunking. A full size-by-type matrix or stress benchmark is not required. These constructor checks do not impose a new policy on SQLite.
- [ ] Test ragged/nested lists, empty/unit/one-component products, mixed products, SQL NULL versus empty collections, nested JSON null and presence tests after projection.
- [ ] Bind serialized JSON collections separately; verify they decode as arrays rather than strings. Inspect PostgreSQL result/column types in addition to response JSON.
- [ ] Verify multi-column ID key order and the first-key-column presence test for missing objects.
- [ ] Test bare output aliases, compound sort expressions, alias shadowing, hidden sort inputs, constant sort removal, ascending/descending order and LIMIT placement.
- [ ] Cover output references in compound sort expressions with a representative registered function. If the implementation includes functions whose values can change between calls, add a focused regression for reuse of the output value; do not introduce such functions or a general call-count framework solely to satisfy this milestone.
- [ ] Execute DIFFERENCES' scalar/collection division and native comparison cases with separate expected results for SQLite, PostgreSQL and postprocessing. Also record null ordering, text collation and overflow outcomes for tested versions.

## M5 — Import both datasets and integrate

References: IMPORT-01, IMPORT-02, IMPORT-03, RUN-03, TYPE-01, TYPE-03, TYPE-04, SQL-01.

Acceptance:

- [ ] Add pinned importer dependencies, explicit source mappings and conversions for all named collection and boolean fields.
- [ ] Check that a value not matching its declared type fails the import, naming table and column, without committing a partial import. Cover nested nulls and top-level JSON-null normalization.
- [ ] Check row counts and representative scalar and collection values for both datasets.
- [ ] Execute representative dataset examples, missing-object and two-hop traversal queries through the Lean executable.
- [ ] Run SQLite regressions and PostgreSQL live tests after import; reimport test data after storage-mapping changes.

## M6 — Final documentation and completion

References: all DESIGN requirements.

Acceptance:

- [ ] Assemble passing evidence for `lake build`, `lake exe test`, `lake exe sqlitetest`, added live backend tests and importer/conversion tests; record exact commands and prerequisites. Rerun checks affected by subsequent changes; do not repeat unchanged checks solely for handoff.
- [ ] Document actual setup, pinned versions, libpq installation, connection/env behavior, importer commands and test commands in the appropriate repository usage docs.
- [ ] Correct stale README CLI guidance. (The LANGUAGE passages that presented SQLite division/comparison behavior as universal were corrected in M3.)
- [ ] Add actual outcomes, versions and test references to DIFFERENCES; preserve labels for unexecuted expectations.
- [ ] Confirm every requirement ID has acceptance evidence or an explicitly reported unresolved limitation. Completion requires both datasets imported and queried successfully on PostgreSQL and passing SQLite regressions; unavailable integration checks prevent claiming completion.

Do not expand this work to the non-goals in DESIGN. The evidence above, rather than document checkboxes alone, determines completion.
