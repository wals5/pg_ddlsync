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
    ("006", "MIX-08.float-precision@sub", C,
     "if (extra_float_digits < 3)", "if (false)"),
    ("015", "ROUTE-21.direct@refresh-1", C,
     "(void) GetCurrentTransactionId();", "(void) 0;"),
    ("030", "OPS-02.swapped@bindings", "tools/schema.sql",
     "('identity sequence', s.seqrelid::regclass::text),", ""),
    ("082", "DEP-12.check@publisher", C,
     "check_rebuilt_expressions(relid, pre->rebuild, false);", "(void) 0;"),
]


def run_test(work, env, test, label, mutant):
    script, = (work / "t").glob(test + "_*.pl")
    with tempfile.TemporaryDirectory() as data:
        log = Path(data) / "log"
        log.mkdir()
        result = subprocess.run(
            ["prove", "-v", "-I", str(PG / "src/test/perl"), "-I", ".", str(script)],
            cwd=work, env=dict(env, TESTDATADIR=data, TESTLOGDIR=str(log)),
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=180)
        output = result.stdout
        expected = "not ok" if mutant else "ok"
        match = rf"^{expected} \d+ - {re.escape(label)}(?: |$)(?!.*#\s*(?:SKIP|TODO))"
        if (bool(result.returncode) != mutant
                or not re.search(match, output, re.M | re.I)
                or not re.search(r"^1\.\.\d+$", output, re.M)
                or "Bailout" in output or "Parse errors:" in output):
            print(output[-3000:])
            raise SystemExit(f"{script.name} expected {expected} for {label}")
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
    for test, label, file, old, new in MUTATIONS:
        path = work / file
        source = path.read_text()
        if source.count(old) != 1:
            raise SystemExit(f"{label} needs exactly one matching change in {file}")
        run_test(work, env, test, label, False)
        path.write_text(source.replace(old, new))
        if file == C:
            build()
        run_test(work, env, test, label, True)
        path.write_text(source)
        if file == C:
            shutil.copyfile(original, library)
    print(f"{len(MUTATIONS)} mutations detected")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        main(Path(directory))
