"""TEMPORARY: write docker/postgres/fixtures.sql, small PostgreSQL fixture tables for M3.

Copies a referentially complete subset of real rows from data/graphs-small.db and
data/sym-ob-small.db into the schemas graphs_small and sym_ob_small, with the storage types
of DESIGN TYPE-01 (bigint, boolean, text, jsonb). Replaced by the importer (IMPORT-01).

    python -I docker/postgres/make_fixtures.py
"""
import json
import sqlite3
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = Path(__file__).resolve().parent / "fixtures.sql"


def lit(v, kind):
    if v is None:
        return "NULL"
    if kind == "bigint":
        return str(int(v))
    if kind == "boolean":
        return {0: "FALSE", 1: "TRUE"}[v]
    if kind == "jsonb":
        text = json.dumps(json.loads(v), separators=(",", ":"))
        return "'" + text.replace("'", "''") + "'::jsonb"
    return "'" + str(v).replace("'", "''") + "'"


def table(lines, schema, name, cols, rows, extra=""):
    """cols: [(column, pg type, sqlite type kind)]; the first column is the primary key."""
    q = lambda s: '"' + s.replace('"', '""') + '"'
    defs = [f"{q(c)} {t}" + (" PRIMARY KEY" if i == 0 else "") for i, (c, t) in enumerate(cols)]
    lines.append(f"CREATE TABLE {q(schema)}.{q(name)} ({', '.join(defs)}{extra});")
    for r in rows:
        vals = ", ".join(lit(v, t) for v, (_, t) in zip(r, cols))
        lines.append(f"INSERT INTO {q(schema)}.{q(name)} VALUES ({vals});")


def graphs_small(lines):
    con = sqlite3.connect(f"file:{ROOT / 'data' / 'graphs-small.db'}?mode=ro", uri=True)
    info = con.execute("PRAGMA table_info(graph)").fetchall()
    bools = {"is_regular", "is_connected", "is_tree", "is_forest", "is_bipartite", "is_planar", "is_eulerian"}
    cols = [(c[1], "jsonb" if c[1] == "degree_sequence" else "boolean" if c[1] in bools
             else "text" if c[2].upper() == "TEXT" else "bigint") for c in info]
    # Every graph on up to 5 vertices, plus a few on 8 for larger values.
    rows = con.execute("SELECT * FROM graph WHERE num_vertices <= 5 OR graph6 IN "
                       "('G~~~~{', 'G???Fw', 'G?`ad?') ORDER BY id").fetchall()
    table(lines, "graphs_small", "graph", cols, rows, ', UNIQUE ("graph6")')
    return len(rows)


def sym_ob_small(lines):
    con = sqlite3.connect(f"file:{ROOT / 'data' / 'sym-ob-small.db'}?mode=ro", uri=True)
    # Small maniplexes: the 4 smallest polytopal, 3 smallest self-dual, 2 with a color group.
    ids = [r[0] for r in con.execute(
        "SELECT id FROM (SELECT id FROM maniplex WHERE polytopality = 'Polytopal' ORDER BY size, id LIMIT 4) "
        "UNION SELECT id FROM (SELECT id FROM maniplex WHERE cl_one_skeleton_id = cl_one_coskeleton_id ORDER BY size, id LIMIT 3) "
        "UNION SELECT id FROM (SELECT id FROM maniplex WHERE color_group <> '[]' ORDER BY size, id LIMIT 2)")]
    mani = con.execute(f"SELECT * FROM maniplex WHERE id IN ({','.join('?' * len(ids))}) ORDER BY id", ids).fetchall()
    mcols = [c[1] for c in con.execute("PRAGMA table_info(maniplex)")]
    cl_ids = sorted({r[mcols.index(c)] for r in mani for c in
                     ("cl_flag_graph_id", "cl_one_skeleton_id", "cl_one_coskeleton_id")})
    cls = con.execute(f"SELECT * FROM canonicallabeling WHERE id IN ({','.join('?' * len(cl_ids))}) ORDER BY id", cl_ids).fetchall()
    ccols = [c[1] for c in con.execute("PRAGMA table_info(canonicallabeling)")]
    g_ids = {r[ccols.index("graph_in_sparse6_id")] for r in cls}
    refs = con.execute(f"SELECT * FROM graphexternalreference WHERE graph_id IN ({','.join('?' * len(g_ids))}) ORDER BY id",
                       sorted(g_ids)).fetchall()
    if not refs:  # keep one external reference and its graph
        refs = con.execute("SELECT r.* FROM graphexternalreference r JOIN graph g ON g.id = r.graph_id "
                           "WHERE r.source = 'HoG' ORDER BY g.\"order\", r.id LIMIT 1").fetchall()
    rcols = [c[1] for c in con.execute("PRAGMA table_info(graphexternalreference)")]
    g_ids |= {r[rcols.index("graph_id")] for r in refs}
    graphs = con.execute(f"SELECT * FROM graph WHERE id IN ({','.join('?' * len(g_ids))}) ORDER BY id", sorted(g_ids)).fetchall()
    params = con.execute("SELECT * FROM clparameters").fetchall()

    def kinds(table, overrides):
        return [(c[1], overrides.get(c[1], "text" if c[2].upper() == "TEXT" else "bigint"))
                for c in con.execute(f"PRAGMA table_info({table})")]

    table(lines, "sym_ob_small", "clparameters", kinds("clparameters", {}), params)
    table(lines, "sym_ob_small", "graph", kinds("graph", {"degree_sequence": "jsonb"}), graphs,
          ', UNIQUE ("graph_in_sparse6")')
    table(lines, "sym_ob_small", "canonicallabeling", kinds("canonicallabeling", {"vertices_in_canonical_order": "jsonb"}), cls,
          ', FOREIGN KEY ("graph_in_sparse6_id") REFERENCES "sym_ob_small"."graph" ("id")'
          ', FOREIGN KEY ("parameters_id") REFERENCES "sym_ob_small"."clparameters" ("id")')
    table(lines, "sym_ob_small", "maniplex",
          kinds("maniplex", {"schlafli_symbol": "jsonb", "generators": "jsonb", "color_group": "jsonb",
                             "orientable": "boolean"}), mani,
          ''.join(f', FOREIGN KEY ("{c}") REFERENCES "sym_ob_small"."canonicallabeling" ("id")'
                  for c in ("cl_flag_graph_id", "cl_one_skeleton_id", "cl_one_coskeleton_id")))
    table(lines, "sym_ob_small", "graphexternalreference", kinds("graphexternalreference", {}), refs,
          ', FOREIGN KEY ("graph_id") REFERENCES "sym_ob_small"."graph" ("id")')
    return {"maniplex": len(mani), "canonicallabeling": len(cls), "graph": len(graphs),
            "graphexternalreference": len(refs), "clparameters": len(params)}


lines = ["-- GENERATED by docker/postgres/make_fixtures.py from data/*.db. TEMPORARY M3 fixtures;",
         "-- the importer (IMPORT-01) replaces them. Run as the schema owner `mathql`.",
         "BEGIN;",
         "DROP TABLE IF EXISTS graphs_small.graph;",
         "DROP TABLE IF EXISTS sym_ob_small.graphexternalreference, sym_ob_small.maniplex,",
         "  sym_ob_small.canonicallabeling, sym_ob_small.graph, sym_ob_small.clparameters;",
         "-- A decoy outside the dataset schemas: a backend that fell back to `public` would read it.",
         "DROP TABLE IF EXISTS public.graph;",
         "CREATE TABLE public.graph (id bigint PRIMARY KEY, graph6 text, num_vertices bigint);",
         "INSERT INTO public.graph VALUES (1, 'DECOY', -1);"]
n = graphs_small(lines)
counts = sym_ob_small(lines)
lines.append("COMMIT;")
OUT.write_text("\n".join(lines) + "\n", encoding="utf-8", newline="\n")
print(f"wrote {OUT}: graphs_small.graph {n} rows; sym_ob_small {counts}")
