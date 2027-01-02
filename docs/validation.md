# Migration and upgrade validation

Run the following commands from a PostgreSQL 19 source tree built with TAP support, with the extension in `contrib/pg_ddlsync`. Each test builds its own local databases. Keep the standard [test matrix](../TEST_MATRIX.md) run separate, because a focused `make check` replaces the TAP logs.

## Timing the suite

Use `PROVE_FLAGS` to time each TAP file and choose the number of concurrent files. The make job count alone does not parallelize TAP. CI uses three workers and also sets up the previous installation for the upgrade test.

```sh
PG_DDLSYNC_LOAD=1 make -C contrib/pg_ddlsync check PROVE_FLAGS="--timer -j 3"
(cd contrib/pg_ddlsync && PG_DDLSYNC_LOAD=1 perl tools/check_matrix.pl)
```

Omit `PG_DDLSYNC_LOAD` from both commands for routine P0/P1 checks. Use the elapsed time in the TAP summary for the suite. Per-file times overlap during a parallel run. To compare individual files on a quiet machine, repeat the same selection with one worker.

```sh
make -C contrib/pg_ddlsync check PROVE_FLAGS="--timer -j 1" \
  PROVE_TESTS="t/036_schema_matrix.pl t/038_data_types.pl"
```

For the four-node test, search `tmp_check/log/regress_log_001_basic` for `four nodes`. Each entry measures the interval since the previous entry. A new value in the shared dictionary marks each completed group of operations. The cascade entries separate work before the marker from delivery to B, C and, when required, D. They identify the calling line. Intervals of at least one second also appear in CI output. This is a diagnostic threshold only.

## Testing the tests

After the full build and matrix check, run the same mutation checks as CI on Linux.

```sh
(cd contrib/pg_ddlsync && python3 .github/regress/mutations.py)
```

The runner copies the temporary PostgreSQL installation and the extension sources into a private directory. Each selected TAP file must pass on the original code. A single edit must then make every named matrix observation for that edit fail in a completed test. For example, weakening the relay table lock must break both the unmapped and already-mapped registration cases. A missing edit, compilation failure, timeout, missing observation or surviving edit fails the run. The normal test logs remain available.

Add a small edit to `MUTATIONS` for a failure mechanism that could otherwise escape. Choose a check that observes the effect on a user, such as the value of a backfilled row or the binding of an identity sequence. Keep the edit unique and update it when refactoring the corresponding code. This sample measures detection of those particular errors only.

### Checking concurrent changes

A passing syntax comparison cannot tell which session went first. Declare the cases in the matrix separately from the TAP loops. For example, CON-21 requires eight cases from two ways to add a member, two orders and two transaction outcomes. Each case has separate observations for waiting, the second command's result and the final catalog state. Removing any one of those observations fails the matrix check even if every remaining assertion passes.

Use `wait_for_ddl` in `t/DDLSync.pm` with a background psql session and the expected blocker's PID. It sends the statement, observes the blocker or an early finish, and leaves the session open for the caller to release the holder and read SQLSTATE. Only omit the PID for a queue where the immediate blocker can change. Also run a control that must finish while an unrelated lock is still held. On a relay, check the next write at the last subscriber.

## Crash recovery

The ten [P0 crash cases](../TEST_MATRIX.md#crash-recovery-on-the-original-nodes) run in the routine suite. To repeat just these cases, run

```sh
make -C contrib/pg_ddlsync check PROVE_FLAGS="--timer -j 3" \
  PROVE_TESTS="t/086_crash_recovery.pl t/087_crash_cascade.pl t/088_crash_decoding.pl"
```

These tests enable fsync, full-page writes and synchronous commit. They stop PostgreSQL in immediate mode and restart the same data directory. The direct and cascade tests locate the blocked apply worker before stopping it. The decoding test checks for a durable commit awaiting feedback and an open transaction with a spill file. Standby promotion is covered separately by REC-11 through REC-15 and REC-17 through REC-18.

## Reproducible migration sequences

`t/078_migration_sequences.pl` runs 16 steps each for seeds 19 and 97. Each step uses the columns of a native PostgreSQL temporary table to choose legal DDL, including reuse of dropped column names. The test runs the same transaction on the publisher. After a marker reaches the subscriber it compares both schemas and all rows with the temporary table, including after rollback and rollback to a savepoint.

The TAP log records the seed, step and SQL in execution order. Append a failing seed or try additional sequences with the following command.

```sh
PG_DDLSYNC_SEEDS=1,7,42 make -C contrib/pg_ddlsync check PROVE_TESTS=t/078_migration_sequences.pl
```

## Cross-table retry and concurrent cleanup

```sh
make -C contrib/pg_ddlsync check PROVE_TESTS=t/063_operations.pl
```

Two sessions migrate orders and payments in opposite order. The test forces a lock timeout, checks that the failed session left no changes, and retries while the subscriber is paused. Cleanup and vacuum overlap a later uncommitted migration. After resuming, the subscriber must apply the queued changes in order, increment the payment once and accept a fresh default and insert.

## Wide tables

```sh
PG_DDLSYNC_SCALE=smoke make -C contrib/pg_ddlsync check PROVE_TESTS=t/092_scale.pl
PG_DDLSYNC_SCALE=full PG_TEST_TIMEOUT_DEFAULT=1800 \
  make -C contrib/pg_ddlsync check PROVE_TESTS=t/092_scale.pl
```

The smoke run uses 20 tables and runs by default with `PG_DDLSYNC_LOAD=1`. The full run creates 10,000 tables on each node, each with a primary key, two secondary indexes and 64 integer data columns. Every table receives one historical row, a new column with its own constant default, and a second row with an explicit override. Check all fields, registrations, valid index counts, defaults and apply errors. The test reports writer time, additional catch-up time and database sizes. Record the PostgreSQL build, hardware and available disk space when comparing runs. Allow room for WAL, logs and temporary files beyond the database sizes.

## 24-hour soak

```sh
PG_DDLSYNC_LOAD=1 PG_DDLSYNC_SOAK_SECONDS=86400 \
  PG_DDLSYNC_PAUSE_INTERVAL=1800 PG_DDLSYNC_SUBSCRIBERS=2 PG_DDLSYNC_SOAK_TPS=200 \
  make -C contrib/pg_ddlsync check PROVE_TESTS=t/091_soak.pl
```

Use a dedicated host with enough headroom for a slow subscriber's retained WAL. Four clients update 1,024 keys during repeated migrations. The final subscriber pauses about once every 30 minutes for approximately 60 seconds. A new payment marker measures catch-up after each pause. Omit `PG_DDLSYNC_PAUSE_INTERVAL` for a single initial pause. To exercise repeated pauses quickly, use a 12-second run with a 4-second interval. Compare latency percentiles, backlog, retained WAL, database size and final catch-up time across equivalent runs. Verify both destinations match the publisher and each other after the last migration. A short run validates the workload setup only.

## Upgrade rehearsal

CI installs pg_ddlsync 1.1.0 and 2.0.0 under separate prefixes using the same PostgreSQL 19 build. For a local rehearsal, point either or both variables at absolute installation prefixes with matching build options, block sizes and the 1.0 SQL catalog layout.

```sh
PG_DDLSYNC_PREVIOUS_INSTALL=/path/to/1.1.0 \
PG_DDLSYNC_V2_INSTALL=/path/to/2.0.0 \
  make -C contrib/pg_ddlsync check PROVE_TESTS="t/062_build_upgrade.pl t/111_upgrade_publications.pl"
```

`t/111` uses the 2.0.0 installation to create legacy publications before switching binaries. It checks preview, rollback, repeated application and the documented unfiltered dump and restore. It also verifies business memberships, registrations and the next migration.

`t/062` runs once per supplied installation. The test stops both temporary servers with the original binary, starts the same data directories with the current build and checks registration refresh, schema, generated values and a fresh migration. With a protocol 1 build, it queues a monetary backfill, confirms that protocol 2 refuses the old event, then restarts the old binaries to drain it. It compares the original amount with a new write after the upgrade. Install es_AR.UTF-8 or de_DE.UTF-8 to exercise decimal commas. It leaves both installations untouched.

Protocol 1 events carry locale-specific monetary literals. Protocol 2 always uses the C locale for DDL. Protocol 2 also counts characters in registration signatures across server encodings. The worker checks the protocol before filtering publications. A version mismatch stops replay even on a branch that would have skipped that event. Keep writes paused and drain pending events with the original matching binaries and locale settings. Do not skip the transaction. Previously applied rows in the channel history do not need to be removed.

Rehearse on copies of the deployment with representative tables and data. A dump and restore validates logical reconstruction. A binary replacement or PostgreSQL major upgrade needs its own rehearsal.

1. Record the source and destination PostgreSQL versions, extension build identifiers, SQL extension versions and configuration on each node. Inventory the registered tables by qualified name, publications, subscriptions, expected slot names and sequence positions.
2. Stop migrations and application writes. Wait for a committed marker on every intended destination and drain the registration and DDL backlog. Save the [status and schema reports](operations.md#check-one-node) and representative rows, including stored generated values, historical backfills and sequence-generated IDs.
3. Prepare a tested restore point. For a PostgreSQL major upgrade, verify extension availability on the target release and run the target release's `pg_upgrade --check` using the planned source and destination configuration. Review that release's logical replication upgrade prerequisites. Stop if a required slot or subscription cannot be preserved or reconstructed from a verified snapshot.
4. Once every hop has drained, disable the affected subscriptions. Stop downstream nodes before their publishers to avoid disconnects on subscriptions with `disable_on_error`. Install compatible extension binaries on all nodes and restart with the extension preloaded. This repository ships SQL version 1.0. Run an SQL extension update only when the target distribution supplies an applicable update path.
5. [Check and repair legacy publications](operations.md#upgrade-existing-publications) on each node while subscriptions remain disabled. Re-enable the subscriptions that were active before the upgrade. Before allowing writes, compare the registrations, schemas, rows and sequence positions to the baseline. Verify the expected outgoing slots, incoming subscriptions, READY mappings and replication progress on each hop. Resolve any missing WAL or registration before resuming.
6. In the rehearsal, migrate a representative table with a constant default, insert a row using that default and update an existing row. Verify the backfill, new values, index validity and next sequence-generated key on each intended destination. Check that apply errors and missing updates did not increase. Practice restoring the previous build and data from the restore point if any check fails.

## Compare PostgreSQL regression syntax

After a full in-tree test run on Linux, run the same comparison as CI from the Git checkout in `contrib/pg_ddlsync`.

```sh
python3 .github/regress/check.py
```

The check uses the PostgreSQL build, its temporary installation and the node logs left by `make check`. It compiles test helpers in a temporary directory, splits the scheduled core SQL and logged client batches with the psql lexer and parses table and index DDL in a disposable instance. It substitutes an empty string for quoted psql literal variables. It never executes the extracted statements. CI reports any missing syntax and an upstream source file.

CI compares table and index subcommands, selected creation features, index methods, constraint kinds in ALTER commands, and targets of rename, comment, schema moves and drops. It checks explicit built-in column types and groups arrays by element type. Declared array dimensions are checked separately from the element type.

For each multi-action `ALTER TABLE`, CI checks both the set of actions and their exact order including repetitions. Dropping two columns and dropping three share the same one-element set but count as different sequences. It distinguishes DROP DEFAULT, SET DEFAULT, literal SET DEFAULT NULL and ALTER TYPE with or without USING, including their positions in combined commands. Other expression details require behavioral tests.

The comparison includes setup, local actions and expected rejections. It skips unparseable input, SQL inside procedural code, inferred types, and statements absent from the logs. Use the [test matrix](../TEST_MATRIX.md) to verify behavior, including historical rows, transaction rollback and the next write. A full syntax match alone cannot demonstrate replay correctness.

## Source and execution checks

Use the [test workflow](../.github/workflows/test.yml) on a clean in-tree GCC build. Only the extension gets coverage flags. The workflow uses a fresh profile directory and the same parallel TAP run as the matrix. Rebuild the module normally before installing it outside the test run.

- `check.py` compares the plugin switch with the PG19 `AlterTableType` enum. It follows direct rewrite flag assignments back through the two dispatch functions in `tablecmds.c` and intersects their actions with raw grammar assignments. The plugin precheck identifies sync-capable cases by following shared labels and fallthroughs to the sync flag. Review the three non-synchronized rewrites on a PostgreSQL update. The remaining rewrite actions generate ordered pairs with repetition and permutations of three distinct actions. The raw parser must find each exact order on its own MIX-25 publisher table. PAIR-01 and PAIR-02 require standalone two-action publisher statements in both orders, including repetitions. Split SET and DROP DEFAULT to get 16 choices from 15 raw actions. Check all 256 orders and 225 shared-target orders using the column or CHECK name from the raw tree. REPLICA IDENTITY is table-wide. The parser checks syntax and targets. TAP separately checks native PG19 and managed SQLSTATE, channel changes, progress, definitions and writes on both nodes. This scan depends on the pinned source layout and does not infer transitive callers.
- `entrypoints.py` checks C exports against the installation SQL, adds module initialization and finds function pointers from GCC's call graph. These include hooks, TableAM methods, transaction callbacks, walkers and deferred handlers. A separate check lists the channel operations that share the insert callback. Review any changed inventory, including removed entries.
- `Trace.pm` gives each TAP file its own GCC counters. The optional second argument to `check_matrix.pl` writes the observation-to-log index only after a successful matrix check. The script that passed a selected observation must execute the corresponding function. Each channel witness requires send and apply in that script. An unexecuted function or a newly exercised boundary requires review.

A script can contain many statements and several nodes. A function hit establishes execution somewhere in that script. It cannot identify the exact statement, backend or branch. Verify the observation against the code path and use a focused negative control or mutation to check causality. GCC counts can include inherited counters and omit abruptly terminated processes. Do not interpret them as event counts.
