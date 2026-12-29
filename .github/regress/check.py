"""Compare upstream table DDL syntax with the SQL exercised by make check."""

from itertools import permutations, product
import os
import re
import subprocess
import sys
import tempfile
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
EXT = Path.cwd()
PG = EXT.parent.parent
REGRESS = PG / "src/test/regress"
DDL = re.compile(
    r"^(?:(?:ALTER|DROP)\s+(?:TABLE|INDEX)|"
    r"CREATE\s+(?:(?:UNLOGGED|GLOBAL|LOCAL|TEMPORARY|TEMP|UNIQUE)\s+)*(?:INDEX|TABLE)|"
    r"COMMENT\s+ON\s+(?:TABLE|INDEX|COLUMN|CONSTRAINT))\b", re.I)
LOG = re.compile(r"^[^\n]*?client backend\[\d+\] [^\n]*?LOG:\s+statement: ([^\n]*(?:\n\t[^\n]*)*)", re.M)


def statements(path, split):
    if path.suffix == ".sql":
        with path.open("rb") as src:
            data = subprocess.check_output([split], stdin=src)
    else:
        # One client statement can be a batch, e.g. SET ROLE ...; CREATE TABLE ...
        batches = LOG.findall(path.read_text(errors="replace"))
        data = subprocess.check_output([split, "--log"], input="\n;\n".join(batches).encode())
    for query in data.decode(errors="replace").split("\0"):
        query = re.sub(r"^(?:\s+|--[^\n]*(?:\n|$)|/\*.*?\*/)*", "", query, flags=re.S)
        if DDL.match(query):
            yield query


def parse(queries, module):
    # Some regression inputs deliberately violate the grammar. Count them
    # separately. Only the test module sees the original SQL as data.
    setup = """
CREATE FUNCTION ddl_shapes(text) RETURNS text AS :'module' LANGUAGE C STRICT;
CREATE FUNCTION parse_only(q text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN ddl_shapes(q);
EXCEPTION WHEN syntax_error_or_access_rule_violation OR data_exception OR feature_not_supported THEN
    RETURN 'skip';
END $$;
CREATE TEMP TABLE inputs(id int, q text);
COPY inputs FROM STDIN;
"""
    rows = "".join(f"{i}\t{q.encode().hex()}\n" for i, q in enumerate(queries))
    sql = setup + rows + "\\.\nSELECT parse_only(convert_from(decode(q,'hex'),'UTF8')) FROM inputs ORDER BY id;"
    result = subprocess.check_output(
        ["psql", "-XqAt", "-v", "ON_ERROR_STOP=1", "-v", f"module={module}"],
        input=sql, text=True).splitlines()
    if len(result) != len(queries):
        raise RuntimeError("incomplete raw parser output")
    return dict(zip(queries, result))


def enum_names():
    header = (PG / "src/include/nodes/parsenodes.h").read_text()
    names = {}
    for enum, prefix, keys in (
        ("AlterTableType", "AT_", ("alter", "index_alter")),
        ("ConstrType", "CONSTR_", ("constraint",)),
        ("ObjectType", "OBJECT_", ("rename", "comment", "drop", "schema")),
    ):
        body = header.split("typedef enum " + enum, 1)[1].split("}", 1)[0]
        values = re.findall(rf"^\s*({prefix}\w+)", body, re.M)
        for key in keys:
            names[key] = values
    return names


def collect(files, parsed, builtins, names):
    shapes = defaultdict(dict)
    skipped = 0
    for query, source in files.items():
        if parsed[query] == "skip":
            skipped += 1
            continue
        for stmt in parsed[query].split(";"):
            order = []
            variants = []
            targets = []
            for key, item in re.findall(r"(\w+)=([^\s]+)", stmt):
                if key in names:
                    item = names[key][int(item)]
                if key == "alter":
                    order.append(item)
                    variants.append(item)
                if key == "variant" and variants:
                    variants[-1] = item
                if key == "target":
                    targets.append(item)
                    continue
                if key == "type":
                    item, _, dimensions = item.rpartition(":")
                    if item not in builtins:
                        continue
                    key = "scalar"
                    if dimensions != "0":
                        key = "array"
                        item += "[]"
                        shapes["dimensions"].setdefault(dimensions, source)
                shapes[key].setdefault(item, source)
            if len(order) > 1:
                shapes["combined"].setdefault(tuple(sorted(set(order))), source)
                shapes["ordered"].setdefault(tuple(order), source)
                if source == "099_rewrite_orders_pub.log":
                    probe = re.match(r"ALTER TABLE rw_([a-z_]+) ", query)
                    if probe:
                        shapes["rewrite"][probe[1]] = tuple(order)
                if source == "101_ordered_pairs_pub.log":
                    probe = re.match(r"ALTER TABLE (pair|same)_([a-z]+)_([a-z]+) ", query)
                    if probe:
                        shapes["pairs"][probe.groups()] = tuple(zip(variants, targets, strict=True))
                if order != variants:
                    shapes["variant_order"].setdefault(tuple(variants), source)
    print(f"  {len(files)} distinct candidate statements, {skipped} unparseable")
    return shapes


def rewrite_actions(src, plugin, types):
    """Find raw ALTER actions whose core preparation or execution can request a rewrite."""
    core = (src / "backend/commands/tablecmds.c").read_text()
    grammar = (src / "backend/parser/gram.y").read_text()
    raw = set(re.findall(r"->subtype\s*=\s*(AT_\w+)", grammar))
    functions = dict(re.findall(r"^(\w+)(\([^;]*?\n\{.*?^\})", core, re.M | re.S))
    writers = {name for name, body in functions.items() if re.search(r"->rewrite\s*\|=", body)}
    actions = set()
    found = set()
    for dispatch in ("ATPrepCmd", "ATExecCmd"):
        for group in functions[dispatch].split("break;"):
            calls = writers.intersection(re.findall(r"\b(\w+)\(", group))
            if calls:
                found.update(calls)
                actions.update(raw.intersection(re.findall(r"case (AT_\w+):", group)))
    if found != writers or not actions:
        raise RuntimeError(f"review core rewrite dispatch, unclassified writers {writers - found}")

    # Follow the shared labels and explicit fallthroughs of the precheck.
    validate = plugin.split("\nvalidate_alter_table_cmds_pre(", 1)[1].split("\n}", 1)[0]
    arms = re.split(r"case (AT_\w+):", validate)[1:]
    cases = set(arms[::2])
    if cases != types or not raw <= types:
        raise RuntimeError(f"review AlterTableType cases {sorted((cases ^ types) | (raw - types))}")
    synced, group = set(), set()
    for name, body in zip(arms[::2], arms[1::2]):
        group.add(name)
        if not body.strip() or body.rstrip().endswith("pg_fallthrough;"):
            continue
        if "has_sync_cmd = true;" in body:
            synced.update(group)
        group.clear()
    print(f"ALTER cases {len(cases)}/{len(types)}, {len(raw)} raw grammar actions, {len(synced)} sync-capable")
    if actions - synced != {"AT_SetLogged", "AT_SetUnLogged", "AT_SetAccessMethod"}:
        raise RuntimeError(f"review non-synchronized rewrites {sorted(actions - synced)}")
    print(f"PG rewrite producers {sorted(writers)}")
    print(f"Raw rewrite actions {sorted(actions)}")
    return actions & synced, synced


def compare_rewrites(observed, types):
    actions, synced = rewrite_actions(PG / "src", (EXT / "pg_ddlsync.c").read_text(), types)
    keys = {"AT_AlterColumnType": "type", "AT_AddColumn": "add", "AT_SetExpression": "expr"}
    if keys.keys() != actions:
        raise RuntimeError(f"review rewrite probes for {keys.keys() ^ actions}")
    expected = set(product(actions, repeat=2)) | set(permutations(actions, 3))
    failed = 0
    for order in sorted(expected):
        key = "_".join(keys[action] for action in order)
        actual = observed["rewrite"].get(key)
        if actual != order:
            print(f"  rw_{key} expected {order}, got {actual}")
            failed += 1
    print(f"PG rewrite orders in publisher probes: {len(expected)-failed}/{len(expected)}")

    # AT_ColumnDefault uses different passes for SET and DROP. Require
    # exactly two actions and their targets in the named publisher test.
    variants = (synced - {"AT_ColumnDefault", "AT_AlterColumnType"}) | {
        "set_default", "drop_default", "type"}
    for kind in ("pair", "same"):
        actions = variants if kind == "pair" else variants - {"AT_ReplicaIdentity"}
        missing = 0
        for order in sorted(product(actions, repeat=2)):
            names = tuple("altercolumntype" if v == "type" else
                          v.removeprefix("AT_").replace("_", "").lower() for v in order)
            key = (kind, *names)
            cols = "xy" if kind == "pair" else "xx"
            expected = tuple((v, "table" if v == "AT_ReplicaIdentity" else col)
                             for v, col in zip(order, cols))
            actual = observed["pairs"].get(key)
            if actual != expected:
                print(f"  {'_'.join(key)} expected {expected}, got {actual}")
                missing += 1
        count = len(actions) ** 2
        print(f"Exact {kind} orders and targets in publisher probes: {count-missing}/{count}")
        failed += missing
    return bool(failed)


def compare(work):
    names = [name for line in (REGRESS / "parallel_schedule").read_text().splitlines()
             if line.startswith("test:") for name in line.split()[1:]]
    logs = sorted((EXT / "tmp_check/log").glob("[0-9][0-9][0-9]_*.log"))
    if not names or not logs:
        raise RuntimeError("missing PG regression schedule or TAP logs")
    inputs = [[REGRESS / "sql" / (name + ".sql") for name in names],
              [*sorted((EXT / "sql").glob("*.sql")), *logs]]
    pg, ext = [{q: f.name for f in paths for q in statements(f, work / "split")}
               for paths in inputs]
    parsed = parse(pg.keys() | ext.keys(), work / "shapes.so")
    types = subprocess.check_output(["psql", "-XqAtc", """
SELECT typname FROM pg_type WHERE typnamespace='pg_catalog'::regnamespace
AND typtype IN ('b','r','m') AND left(typname,1)<>'_'"""], text=True)
    enums = enum_names()
    builtins = set(types.splitlines())
    print(f"PostgreSQL regression ({len(names)} scheduled scripts)")
    reference = collect(pg, parsed, builtins, enums)
    print(f"pg_ddlsync (SQL regression and {len(logs)} node logs)")
    observed = collect(ext, parsed, builtins, enums)
    failed = compare_rewrites(observed, set(enums["alter"]))
    print("Syntax presence includes expected rejections and local operations.")
    for category in ("alter", "combined", "ordered", "index_alter", "index",
                     "kind", "constraint", "rename", "comment", "schema", "drop",
                     "scalar", "array",
                     "dimensions", "variant", "variant_order"):
        expected = reference[category]
        if not expected:
            raise RuntimeError(f"no upstream examples for {category}")
        missing = expected.keys() - observed[category].keys()
        print(f"{category}: {len(expected)-len(missing)}/{len(expected)}")
        for shape in sorted(missing):
            print(f"  missing {shape} from {expected[shape]}")
        failed |= bool(missing)
    return int(failed)


def main(work):
    (pg_config,) = (PG / "tmp_install").glob("**/bin/pg_config")
    prefix = pg_config.parent.parent
    os.environ.update(PATH=f"{prefix}/bin:{os.environ['PATH']}",
                      LD_LIBRARY_PATH=f"{prefix}/lib:{os.getenv('LD_LIBRARY_PATH', '')}",
                      PGHOST=str(work), PGDATABASE="postgres", PGPORT="58316")
    src = PG / "src"
    cc = os.getenv("CC", "cc")
    subprocess.check_call([cc, f"-I{src}/include", f"-I{src}/interfaces/libpq",
                           HERE / "split.c", src / "fe_utils/libpgfeutils.a",
                           src / "common/libpgcommon.a", src / "port/libpgport.a",
                           f"-L{prefix}/lib", "-lpq", "-lm", "-o", work / "split"])
    subprocess.check_call([cc, "-shared", "-fPIC", f"-I{src}/include",
                           HERE / "shapes.c", "-o", work / "shapes.so"])
    ctl = ["pg_ctl", "-D", work / "data", "-s", "-w"]
    subprocess.check_call(["initdb", "-D", work / "data", "--no-locale", "-E", "UTF8",
                           "--no-sync"], stdout=subprocess.DEVNULL)
    subprocess.check_call(ctl + ["-l", work / "log", "-o", f"-k {work} -h '' -p 58316", "start"])
    try:
        return compare(work)
    finally:
        subprocess.check_call(ctl + ["-m", "fast", "stop"])


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        sys.exit(main(Path(directory)))
