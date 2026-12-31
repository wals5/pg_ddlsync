"""Cross-check the plugin entry points discovered by GCC against passing TAP observations."""

from collections import defaultdict
import json
from pathlib import Path
import re
import subprocess
import sys


# Each observation must pass in a script whose own profile executed the function.
# The full matrix independently checks every other observation for that case.
WITNESS = {
    "_PG_init": "START-01.base@rows",
    "ddlsync_tableam_handler": "CHAN-01.indexed@storage",
    "ddlsync_exclude_internal_tables": "START-03.all-with-exclusions@members",
    "ddlsync_local_node_id": "REC-06.template-clone@identity",
    "ddlsync_register_table": "CON-11.register-commit@event",
    "ddlsync_unregister_table": "REG-01.unregister@rows",
    "ddlsync_refresh_table": "REG-01.refresh@subscriber",
    "ddlsync_check_downstream": "ROUTE-09.covered-relay@coverage",
    "ddlsync_ProcessUtility": "MIX-24.add-first@events",
    "guard_cascade": "BOUND-04.subscriber@error",
    "migration_xact": "ROUTE-15.named@atomic",
    "migration_subxact": "ROUTE-15.scoped@write",
    "check_ddl_slot_names": "ROUTE-14.duplicate@diagnostic",
    "apply_error_context": "REC-22.index@target",
    "channel_insert": "CON-12.commit@subscriber",
    "channel_multi_insert": "CHAN-01.copy@error",
    "channel_update": "CHAN-01.update@error",
    "channel_delete": "REC-16.cleanup@removed",
    "channel_toast_am": "CHAN-01.indexed@storage",
    "check_early_index_refs": "DEP-13.domain@error",
    "check_inheritance_peers": "BOUND-02.create@error",
    "check_nested_writes": "CON-29.update@error",
    "check_truncate_acl": "TX-06.denied@diagnostic",
    "collect_rebuild_context": "DEP-14.check-float@error",
    "compare_enum_types": "DEP-03.expression@retry",
    "contains_local_oid": "REF-12.tuples@error",
    "lock_ddl_heap": "COL-08.live@definition",
    "finish_alter_table": "MIX-24.type-first@rows-c",
    "finish_comment": "MIX-06.table@updated",
    "finish_drop": "OBJ-02.live@definition",
    "finish_index": "IDX-01.live@definition",
    "finish_prune": "REG-03.cascade@registry",
    "finish_publication": "ROUTE-01.all-tables@rows",
    "finish_rename": "COL-08.live@definition",
    "sync_subscription_post": "ROUTE-21.direct@refresh-1",
}

# PG19 ExecInsert requires an index to take the speculative branch. The
# channel is index-free and adding an index must fail. Check the precondition.
BOUNDARY = {"channel_speculative_insert": "CHAN-01.indexed@indexes"}


# All operation names share a single insert callback. Require a separate
# end-to-end observation for each of them, including relay delivery.
EVENTS = {
    "register_table": "CON-13.move-commit@subscriber",
    "unregister_table": "REG-01.unregister@rows",
    "drop_table": "OBJ-02.live@definition",
    "check_enums": "DEP-03.alter@events",
    "ddl": "MIX-24.type-first@rows-c",
}


def profiles(directory):
    hits = defaultdict(set)
    for data in sorted(directory.glob("*/pg_ddlsync.gcda")):
        notes = data.with_suffix(".gcno")
        if not notes.exists():
            notes.symlink_to(Path("pg_ddlsync.gcno").resolve())
        profile = json.loads(subprocess.check_output(["gcov", "-jt", data]))
        source, = [f for f in profile["files"] if Path(f["file"]).name == "pg_ddlsync.c"]
        for function in source["functions"]:
            scripts = hits[function["name"]]
            if function["execution_count"]:
                scripts.add(data.parent.name)
    return hits


def verify(graph, hits, observations):
    sql = Path("pg_ddlsync--1.0.sql").read_text()
    exports = set(re.findall(r"'MODULE_PATHNAME',\s*'(\w+)'", sql))
    plugin = Path("pg_ddlsync.c").read_text()
    declared = set(re.findall(r"PG_FUNCTION_INFO_V1\((\w+)\)", plugin))
    if not exports or declared != exports:
        raise SystemExit(f"SQL/C exports disagree {declared ^ exports}")
    # GCC records address-taken functions including walkers, callbacks and
    # deferred command handlers. Exclude references to other translation units.
    indirect = set(re.findall(r"^(\w+)/\d+ .*\n(?: .+\n)*?  Address is taken\.", graph, re.M))
    roots = {"_PG_init"} | exports | (indirect & hits.keys())
    expected = WITNESS | BOUNDARY
    if roots != expected.keys():
        raise SystemExit(f"review entry points {sorted(roots ^ expected.keys())}")

    missing = []
    for name, label in expected.items():
        script = observations.get(label)
        if not script or (name in WITNESS and script not in hits[name]):
            missing.append(f"{name} requires {label} in {script or 'a passing script'}")
        print(f"{name} {'boundary' if name in BOUNDARY else 'via'} {label} ({script})")
    operations = set(re.findall(r'\[DDL_\w+\]\s*=\s*"(\w+)"', plugin))
    if operations != EVENTS.keys():
        raise SystemExit(f"review channel operations {sorted(operations ^ EVENTS.keys())}")
    for op, label in EVENTS.items():
        script = observations.get(label)
        if script not in hits["write_event"] & hits["apply_event"]:
            missing.append(f"{op} requires send and apply in the script for {label}")
        print(f"{op} via {label} ({script})")
    for name, scripts in hits.items():
        if not scripts and name not in BOUNDARY:
            missing.append(f"no TAP execution of {name}")
        if scripts and name in BOUNDARY:
            missing.append(f"review newly reachable {name} in {sorted(scripts)}")
    if missing:
        raise SystemExit("\n".join(missing))
    print(f"{len(roots)} plugin entry points, {len(WITNESS)} executed with witnesses, "
          f"{len(BOUNDARY)} boundary, {len(hits)} total GCC function records")


if __name__ == "__main__":
    directory = Path(sys.argv[1])
    index = (directory / "observations").read_text().splitlines()
    verify((directory / "calls").read_text(), profiles(directory),
           {key: log.removeprefix("regress_log_") for key, log in map(str.split, index)})
