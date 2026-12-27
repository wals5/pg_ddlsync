# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(node subscribe);
use Test::More;

my $status = '\i tools/status.sql';
my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $config = "track_commit_timestamp = on\n";
my $sub = node('sub', undef, config => $config);
my $conn = $pub->connstr . ' dbname=postgres';

# A subscription created offline has no local relation mappings.
$sub->safe_psql('postgres', qq{
CREATE SUBSCRIPTION unrelated CONNECTION '$conn' PUBLICATION p_other
    WITH (connect = false, slot_name = NONE);
CREATE SUBSCRIPTION offline CONNECTION '$conn' PUBLICATION p_ddl, p_biz
    WITH (connect = false, slot_name = NONE);
});
my $report = $sub->safe_psql('postgres', $status);
unlike($report, qr/unrelated/, 'OPS-01.disabled@unrelated unrelated native subscription is ignored');
like($report, qr/offline\|disabled/, 'OPS-01.disabled@state subscription');
like($report, qr/ddlsync.ddl_channel\|unknown\|missing mapping/,
	'OPS-01.missing-mapping@state channel mapping is visible even with no registrations');
like($report, qr/offline\|disabled\|\{p_ddl,p_biz\}\|unknown\|unknown\|/,
	'OPS-01.missing-mapping@progress requested publications have no received or applied position');
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION offline');
# Keep the initial copy pending until we have inspected the report.
# The target is registered locally before attaching the new upstream.
$pub->safe_psql('postgres', q{
CREATE TABLE history(id int PRIMARY KEY);
INSERT INTO history VALUES (1)});
$sub->safe_psql('postgres', q{
CREATE TABLE history(id int PRIMARY KEY);
CREATE PUBLICATION p_history FOR TABLE history;
SET pg_ddlsync.require_ready_slot = off;
SELECT ddlsync.register_table('history')});
$sub->safe_psql('postgres',
	"CREATE SUBSCRIPTION live CONNECTION '$conn' PUBLICATION p_ddl, p_biz
    WITH (enabled = false, origin = none, retain_dead_tuples = false)");
like($sub->safe_psql('postgres', $status), qr/public.history\|[^|]+\|sync pending/,
	'OPS-01.initial-copy@pending registration alone does not mean the copy is ready');
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION live ENABLE');
$sub->wait_for_subscription_sync($pub, 'live');
is($sub->safe_psql('postgres', 'SELECT id FROM history'), '1',
	'OPS-01.initial-copy@ready initial copy finishes after enabling the subscription');
my $peer = node('peer', 'CREATE TABLE history(id int PRIMARY KEY)', config => $config);
subscribe($pub, $peer, 'retained', undef, 'WITH (origin = none, retain_dead_tuples = true)');
$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1);
});
$pub->wait_for_catchup('live');
$report = $pub->safe_psql('postgres', $status);
like($report, qr/no incoming channel/, 'OPS-01.publisher-only@worker has no inbound worker');
like($report, qr/public.orders\|[^|]+\|local only\|\{p_biz\}/,
	'OPS-01.publisher-only@inventory qualified publisher table, registration time and publication');
like($report, qr/live\|t\|streaming\|[0-9A-F]+\/[0-9A-F]+/,
	'OPS-01.publisher-only@slot sender and confirmed slot progress');
$report = $sub->safe_psql('postgres', $status);
like($report, qr/live\|running\|.*\|[0-9A-F]+\/[0-9A-F]+\|0\|0\|0\|0$/m,
	'OPS-01.healthy@progress subscriber reports applied progress and counters');
like($report, qr/ddlsync.ddl_channel\|unknown\|ready/, 'OPS-01.healthy@channel ready channel');
like($report, qr/public.orders\|[^|]+\|ready/, 'OPS-01.healthy@table ready business table');

my $reader = $sub->background_psql('postgres');
$reader->query_safe('BEGIN; SELECT * FROM orders');
my $pid = $reader->query_safe('SELECT pg_backend_pid()');
$pub->safe_psql('postgres', 'ALTER TABLE orders ADD COLUMN qty int DEFAULT 4');
$sub->poll_query_until('postgres', qq{
SELECT EXISTS (SELECT FROM pg_stat_subscription
 WHERE subname = 'live' AND $pid = ANY(pg_blocking_pids(pid)))})
  or die 'subscriber reader did not block the change';
like($sub->safe_psql('postgres', $status), qr/live\|waiting for lock/,
	'OPS-01.lock-wait@wait identifies the affected subscription');
$reader->query_safe('COMMIT');
$reader->quit;
$pub->wait_for_catchup('live');
is($sub->safe_psql('postgres', 'SELECT * FROM orders'), '1|4', 'OPS-01.lock-wait@resume migration resumed');

# Simulate the same lost row on both branches. A later transaction on
# another table must arrive even though the earlier UPDATE was skipped.
my @branches = (
	[$sub, 'live', 'missing', '0|0|1|0'],
	[$peer, 'retained', 'deleted', '0|0|0|1']);
my $rows = 'SELECT * FROM orders ORDER BY id';
for my $branch (@branches)
{
	my ($node, $name) = @$branch;
	$pub->wait_for_catchup($name);
	is($node->safe_psql('postgres', $rows), '1|4', "$name has the original order");
	$node->safe_psql('postgres', "ALTER SUBSCRIPTION $name DISABLE");
	$node->poll_query_until('postgres', qq{
SELECT NOT EXISTS (SELECT FROM pg_stat_subscription WHERE subname = '$name' AND pid IS NOT NULL)})
	  or die "waiting for $name to stop";
}
$pub->safe_psql('postgres', q{
BEGIN;
UPDATE orders SET qty = 99 WHERE id = 1;
INSERT INTO orders VALUES (2, 20);
COMMIT});
$pub->safe_psql('postgres', 'INSERT INTO history VALUES (2)');
is($pub->safe_psql('postgres', $rows), "1|99\n2|20",
	'ROUTE-12.missing-update@source publisher retains both orders');
for my $branch (@branches)
{
	my ($node, $name, $kind, $counts) = @$branch;
	my $case = "OPS-01.$kind";
	$node->safe_psql('postgres', 'DELETE FROM orders WHERE id = 1');
	$node->safe_psql('postgres', "ALTER SUBSCRIPTION $name ENABLE");
	$pub->wait_for_catchup($name);
	is($node->safe_psql('postgres', 'SELECT id FROM history ORDER BY id'), "1\n2",
		"ROUTE-12.missing-update\@marker-$kind later transaction arrived once");
	is($node->safe_psql('postgres', $rows), '2|20', "$case\@rows update skipped the missing order");
	my $stats = "FROM pg_stat_subscription_stats WHERE subname = '$name'";
	$node->poll_query_until('postgres',
		"SELECT confl_update_missing + confl_update_deleted = 1 $stats")
	  or die "waiting for $name conflict statistics";
	is($node->safe_psql('postgres', qq{
SELECT apply_error_count, sync_table_error_count, confl_update_missing, confl_update_deleted $stats}),
		$counts, "$case\@native PostgreSQL reports the expected conflict");
	like($node->safe_psql('postgres', $status), qr/^$name\|running\|.*\|\Q$counts\E$/m,
		"$case\@status report distinguishes the conflict while apply is running");
}
$peer->stop;

$sub->append_conf('postgresql.conf', 'max_logical_replication_workers = 0');
$sub->restart;
like($sub->safe_psql('postgres', $status), qr/live\|stopped/,
	'an enabled subscription can have no running worker');

$sub->stop;
$pub->stop;
done_testing();
