"""Require focused TAP checks to catch isolated, single changes to the plugin."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
PG = Path(os.getenv("PG_SOURCE", ROOT.parent.parent)).resolve()
C = "pg_ddlsync.c"

# Each change must match once and fail the named observation in a completed test.
MUTATIONS = [
    ("017", "START-07.schema@rollback", C,
     "if (SearchSysCacheExists2(PUBLICATIONNAMESPACEMAP,",
     "if (false && SearchSysCacheExists2(PUBLICATIONNAMESPACEMAP,"),
    ("024", "REC-23.reused@restore", "pg_ddlsync--1.0.sql",
     "publish_via_partition_root = false,", ""),
    ("104", "CON-23.set-parallel@unchanged", C,
     "if (substream != LOGICALREP_STREAM_OFF)", "if (substream == LOGICALREP_STREAM_ON)"),
    ("104", "CON-24.set-first@detached", C,
     "subid = get_object_address(OBJECT_SUBSCRIPTION,",
     "subid = true ? get_subscription_oid(as->subname, false) : get_object_address(OBJECT_SUBSCRIPTION,"),
    ("105", ("CON-25.add-on@unchanged", "CON-26.create@slot"), C,
     "if (!IsA(outer->stmt, CreateSubscriptionStmt) && !IsA(outer->stmt, AlterSubscriptionStmt))",
     "if (true)"),
    ("106", "REF-21.enum@error", C, "case F_SATISFIES_HASH_PARTITION:", ""),
    ("106", "REF-22.regclass@error", C, "case F_REGCLASSSEND:", ""),
    ("107", "SEQ-03.bigint@error", C, "if (typid != getBaseType(att->atttypid))",
     "if (false && typid != getBaseType(att->atttypid))"),
    ("107", ("OPS-05.detached@report", "OPS-06.cache@report"), "tools/schema.sql",
     "WHERE s.deptype = 'a'", "WHERE false"),
    ("053", "LOCALE-08.lower@report", "tools/schema.sql", "|funccollid [0-9]+", ""),
    ("108", ("CON-29.merge@error", "CON-29.check@error"), C,
     "changed = !equalTupleDescs(", "changed = false && !equalTupleDescs("),
    ("108", ("CON-28.partial@error", "CON-28.identity@error"), C,
     "check_pending_reference(indexid);", "(void) 0;"),
    ("109", "CON-31.index-bare-switch@pub", C,
     "bind_target(cmd, index->relation, relid);", "(void) 0;"),
    ("110", "REF-24.same-index@oids", C, "prepare_reindex(cmd, castNode(ReindexStmt, stmt));",
     "(void) 0;"),
    ("006", "MIX-08.float-precision@sub", C,
     "if (extra_float_digits < 3)", "if (false)"),
    ("015", "ROUTE-21.direct@refresh-1", C,
     "(void) GetCurrentTransactionId();", "(void) 0;"),
    ("030", "OPS-02.swapped@bindings", "tools/schema.sql",
     "('identity sequence', s.seqrelid::regclass::text),", ""),
    ("082", "DEP-12.check@publisher", C,
     "check_rebuilt_expressions(relid, pre->rebuild, false);", "(void) 0;"),
    ("024", "REC-04.array-off@history", "docs/operations.md",
     "-c array_nulls=on ", ""),
    ("053", "LOCALE-06.default@report", "tools/schema.sql",
     "SELECT '\"default\"'::regcollation::oid FROM expressions", "SELECT 0::oid FROM expressions"),
    ("085", "REF-18.array-plain@error", C, "case F_HASH_ARRAY:", ""),
    ("093", "CON-06.register-commit@catalog", C,
     "if (implicit || settings)\n\t\tlock_publication_change(ShareRowExclusiveLock);",
     "if (implicit || settings)\n\t\tlock_publication_change(AccessShareLock);"),
    ("014", "MIX-31.column@error", C,
     "check_virtual_publications(list_make1_oid(relid));", "(void) 0;"),
    ("014", "CON-21.create-option-commit@catalog", C,
     "else if (adding)\n\t\tlock_publication_change(RowExclusiveLock);",
     "else if (adding && alter)\n\t\tlock_publication_change(RowExclusiveLock);"),
    ("096", ("CON-19.commit@atomic", "CON-22.commit@atomic"), C,
     "lock_event_table(event, ShareUpdateExclusiveLock)",
     "lock_event_table(event, AccessShareLock)"),
    ("103", "CON-20.schema@members", C,
     "if (implicit || settings)\n\t\tlock_publication_change(ShareRowExclusiveLock);",
     "if (implicit || settings)\n\t\tlock_publication_change(ShareLock);"),
    ("103", "CON-18.drop-retained@result", C,
     "if (alter && alter->action == AP_DropObjects)", "if (false)"),
    ("094", "DEP-14.check-float@error", C,
     "extra_float_digits <= 0 && has_float_output(type)", "false && has_float_output(type)"),
    ("094", "DEP-15.partial-fallback@error", C,
     "if (!equal(rule->schemas, after.schemas))", "if (false)"),
    ("024", "REC-21.dump@history", "docs/operations.md",
     "PGOPTIONS='-c lc_monetary=C' pg_dump", "pg_dump"),
    ("024", "REC-21.restore@history", "docs/operations.md",
     "-c lc_monetary=C -c array_nulls=on", "-c array_nulls=on"),
    ("053", "LOCALE-06.row@report", "tools/schema.sql",
     " :inputcollids [(]o", " :ignoredcollids [(]o"),
    ("053", "LOCALE-07.rules@rules", "tools/schema.sql",
     "coalesce(db.daticurules, co.collicurules)", "co.collicurules"),
    ("093", "CON-08.option-commit@subscription", C,
     "lock_stored_addition(alter);", "(void) 0;"),
    ("095", "DEP-17.circle-array-expression@error", C,
     "type == CIRCLEOID;", "false;"),
    ("096", "CON-10.commit@atomic", C,
     "lock_stored_addition(castNode(AlterTableStmt, raw->stmt));", "(void) 0;"),
    ("066", "ROUTE-15.named@atomic", C,
     "same_names(slots, pending_routes->slots)", "true"),
    ("097", "MIX-24.add-first@columns-c", C,
     "reset_defaults = lappend(reset_defaults, cname);",
     "reset_defaults = list_make1(cname);"),
    ("102", "MIX-30.stop@events", C,
     "pending_replica_keys = list_append_unique_oid(pending_replica_keys, relid);",
     "pending_replica_keys = list_make1_oid(relid);"),
    ("101", "PAIR-01.replicaidentity-replicaidentity@result", C,
     "if (has_ri)\n\t\t\t\t\tereport_unsupported_managed_ddl(relid);",
     "if (false)\n\t\t\t\t\tereport_unsupported_managed_ddl(relid);"),
]


def run_test(work, env, test):
    script, = (work / "t").glob(test + "_*.pl")
    with tempfile.TemporaryDirectory() as data:
        log = Path(data) / "log"
        log.mkdir()
        result = subprocess.run(
            ["prove", "-v", "-I", str(PG / "src/test/perl"), "-I", ".", str(script)],
            cwd=work, env=dict(env, TESTDATADIR=data, TESTLOGDIR=str(log)),
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=180)
        return result


def verify(result, label, mutant):
    output = result.stdout
    expected = "not ok" if mutant else "ok"
    match = rf"^[ \t]*{expected} \d+ - {re.escape(label)}(?: |$)(?!.*#\s*(?:SKIP|TODO))"
    if (result.returncode != int(mutant)
            or not re.search(match, output, re.M | re.I)
            or not re.search(r"^1\.\.\d+$", output, re.M)
            or re.search(r"Bail ?out[! ]|Parse errors:|Wstat: .*Signal:", output, re.I)):
        print(output[-3000:])
        raise SystemExit(f"expected {expected} for {label}")
    print(f"{label} {expected}", flush=True)


def main(tmp):
    config, = (PG / "tmp_install").glob("**/bin/pg_config")
    runtime = tmp / "runtime"
    shutil.copytree(config.parent.parent, runtime)
    library, = runtime.glob("**/pg_ddlsync.so")
    work = tmp / "extension"
    work.mkdir()
    for name in ("t", "tools", "docs"):
        shutil.copytree(ROOT / name, work / name)
    for name in (C, "Makefile", "pg_ddlsync.control", "pg_ddlsync--1.0.sql", "README.md"):
        shutil.copyfile(ROOT / name, work / name)
    env = dict(os.environ, PATH=f"{runtime}/bin:{os.environ['PATH']}",
               LD_LIBRARY_PATH=f"{runtime}/lib:{os.getenv('LD_LIBRARY_PATH', '')}",
               PG_REGRESS=str(PG / "src/test/regress/pg_regress"), top_builddir=str(PG),
               INITDB_TEMPLATE=str(PG / "tmp_install/initdb-template"), PGPORT="65432")

    def build():
        for suffix in ("o", "so"):
            (work / f"pg_ddlsync.{suffix}").unlink(missing_ok=True)
        subprocess.run(["make", "-s", "USE_PGXS=1", f"PG_CONFIG={config}", library.name],
                       cwd=work, check=True)
        shutil.copyfile(work / library.name, library)

    build()
    original = tmp / library.name
    shutil.copyfile(library, original)
    baseline = {}
    for test, label, file, old, new in MUTATIONS:
        if file == "pg_ddlsync--1.0.sql":
            path, = runtime.rglob(file)
        else:
            path = work / file
        source = path.read_text()
        if source.count(old) != 1:
            raise SystemExit(f"{label} needs exactly one matching change in {file}")
        if test not in baseline:
            baseline[test] = run_test(work, env, test)
        # A single change can break both initial and already-mapped relays.
        labels = (label,) if isinstance(label, str) else label
        for observation in labels:
            verify(baseline[test], observation, False)
        path.write_text(source.replace(old, new))
        if file == C:
            build()
        result = run_test(work, env, test)
        for observation in labels:
            verify(result, observation, True)
        path.write_text(source)
        if file == C:
            shutil.copyfile(original, library)
    print(f"{len(MUTATIONS)} mutations detected")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        main(Path(directory))
