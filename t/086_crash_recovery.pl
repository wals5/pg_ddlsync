# Copyright (c) 2026, PostgreSQL Global Development Group

# Interrupt capture on the publisher and replay on the subscriber.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(durable_node subscribe wait_apply_lock check_payment);

my $pub = durable_node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = durable_node('sub', undef, config => 'max_prepared_transactions = 1');
subscribe($pub, $sub, 'sales', undef,
	'WITH (synchronous_commit = on, disable_on_error = true)');
sub publish { return $pub->safe_psql('postgres', shift); }
sub target { return $sub->safe_psql('postgres', shift); }

publish(q{
CREATE TABLE orders (id int PRIMARY KEY);
CREATE TABLE payments (id int PRIMARY KEY);
CREATE TABLE stock (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES (1);
INSERT INTO payments VALUES (1)});
check_payment($sub, 'sales', 1);

# Checkpoint one open transaction, then commit a different migration while
# the subscriber is offline. The same recovery must distinguish the two.
my $registration = q{SELECT ddlsync.register_table('stock')};
my $registry = 'SELECT relid::text FROM ddlsync.managed_tables ORDER BY 1';
my $orders = 'TABLE orders ORDER BY id';
my $payments = 'TABLE payments ORDER BY id';
my $events = q{SELECT table_name, op_type FROM ddlsync.ddl_channel
WHERE op_type = 'ddl' OR table_name = 'stock' ORDER BY 1, 2};
my $writer = $pub->background_psql('postgres');
$writer->query_safe(qq{
BEGIN;
$registration;
INSERT INTO stock VALUES (1);
ALTER TABLE orders ADD COLUMN canceled int DEFAULT 5;
INSERT INTO orders VALUES (2, 8)});
is($writer->query_safe($orders), "1|5\n2|8",
	'CRASH-01.uncommitted@pending the writer sees the backfill and new order');
is($writer->query_safe("$registry; TABLE stock"), "orders\npayments\nstock\n1",
	'CRASH-07.registration@pending the writer sees the registration and first row');
is($writer->query_safe($events), "orders|ddl\nstock|register_table",
	'CRASH-01.uncommitted@captured both pending events exist before the checkpoint');
target('ALTER SUBSCRIPTION sales DISABLE');
ok($pub->poll_query_until('postgres',
	"SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sales'"),
	'CRASH-02.queued@paused the slot is idle before the payment migration')
  or die 'sales still consuming changes';
publish(q{
CHECKPOINT;
BEGIN;
ALTER TABLE payments ADD COLUMN amount int DEFAULT 10;
INSERT INTO payments VALUES (2, 20);
COMMIT});
$pub->stop('immediate');
eval { $writer->quit; };    # The crash closed this connection.
$pub->start;
is(publish($orders), '1', 'CRASH-01.uncommitted@undo only the original column and order survived');
is(publish($events), 'payments|ddl', 'CRASH-01.uncommitted@events only the committed migration survived');
is(publish($registry), "orders\npayments", 'CRASH-07.registration@undo no orphaned registration');
is(publish('SELECT count(*) FROM stock'), '0', 'CRASH-07.registration@empty stock lost its uncommitted row');
is(publish($payments), "1|10\n2|20", 'CRASH-02.queued@committed the backfill and insert survived');
is(target("$orders; $payments"), "1\n1", 'CRASH-02.queued@pending the target still has both original rows');
target('ALTER SUBSCRIPTION sales ENABLE');
publish('INSERT INTO payments (id) VALUES (3)');
check_payment($sub, 'sales', 3, 'CRASH-02.queued@progress a later payment arrived once');
is(target($payments), "1|10\n2|20\n3|10", 'CRASH-02.queued@rows both defaults and the explicit amount arrived');
is(target(q{SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef
WHERE adrelid = 'payments'::regclass AND adnum = 2}), '10',
	'CRASH-02.queued@default the subscriber also defines the recovered default');
is(target(q{SELECT a.xmin = p.xmin FROM pg_attribute a, payments p
WHERE a.attrelid = 'payments'::regclass AND a.attname = 'amount' AND p.id = 2}), 't',
	'CRASH-02.queued@atomic the queued column and payment committed together');
is(target($orders), '1', 'CRASH-01.uncommitted@subscriber no canceled column or second order reached the target');
is(target("SELECT to_regclass('stock') IS NULL"), 't',
	'CRASH-07.registration@subscriber no aborted table reached the target');

# The only prepared transaction blocks apply across immediate stops. A
# prepared blocker has PID zero in pg_blocking_pids(). Check its original
# transaction ID and inspect the partially applied work on every attempt.
sub interrupt_apply
{
	my ($table, $migration, $inspect, @attempts) = @_;
	target(qq{
BEGIN;
LOCK TABLE $table IN ACCESS SHARE MODE;
PREPARE TRANSACTION 'reader'});
	my $prepared = "SELECT transaction FROM pg_prepared_xacts WHERE gid = 'reader'";
	my $reader = target($prepared);
	publish("BEGIN; $migration; COMMIT");
	while (@attempts)
	{
		my $case = shift @attempts;
		my $pid = wait_apply_lock($sub, 'sales', $table);
		is(target("$prepared AND 0 = ANY(pg_blocking_pids($pid))"), $reader,
			"$case-lock the same prepared reader blocks ALTER on $table");
		$inspect->($case, $pid);
		last unless @attempts;
		target('CHECKPOINT');
		$sub->stop('immediate');
		$sub->start;
	}
	target("ROLLBACK PREPARED 'reader'");
}

interrupt_apply('orders', qq{
$registration;
INSERT INTO stock VALUES (1);
ALTER TABLE orders ADD COLUMN qty int DEFAULT 3;
INSERT INTO orders VALUES (2, 4);
INSERT INTO payments VALUES (4, 40)}, sub {
	my ($case) = @_;
	is(target($registry), "orders\npayments",
		"$case-hidden the earlier registration is invisible while ALTER waits");
}, qw(CRASH-03.ddl@first CRASH-03.ddl@retry));
check_payment($sub, 'sales', 4, 'CRASH-03.ddl@progress the interrupted transaction reached its last write');
is(publish($events), "orders|ddl\npayments|ddl\nstock|register_table",
	'CRASH-07.registration@events the retry captured one registration and one orders migration');
is(target($registry), "orders\npayments\nstock", 'CRASH-07.registration@retry enrolled stock once');
is(target(q{SELECT id, s.xmin = m.xmin FROM stock s JOIN ddlsync.managed_tables m
ON m.relid = 'stock'::regclass}), '1|t',
	'CRASH-07.registration@row the registration and first write committed together');
is(publish($orders), "1|3\n2|4", 'CRASH-01.uncommitted@next a fresh migration reused the aborted key');
is(target($orders), "1|3\n2|4", 'CRASH-03.ddl@rows replay backfilled the original row and inserted the new one');
is(target(q{SELECT a.xmin = o.xmin AND o.xmin = s.xmin AND s.xmin = p.xmin
FROM pg_attribute a, orders o, stock s, payments p
WHERE a.attrelid = 'orders'::regclass AND a.attname = 'qty' AND o.id = 2 AND s.id = 1 AND p.id = 4}),
	't', 'CRASH-03.ddl@atomic the column and all three writes committed together');

interrupt_apply('payments', q{
ALTER TABLE orders ADD COLUMN price int DEFAULT 7;
INSERT INTO orders VALUES (3, 5, 9);
ALTER TABLE payments ADD COLUMN settled boolean DEFAULT false;
INSERT INTO payments VALUES (5, 50, true)}, sub {
	my ($case, $pid) = @_;
	is(target(qq{
SELECT bool_or(mode = 'AccessExclusiveLock'), bool_or(mode = 'RowExclusiveLock')
FROM pg_locks WHERE pid = $pid AND relation = 'orders'::regclass AND granted}),
		't|t', "$case-orders apply holds both DDL and write locks on orders");
	is(target(q{SELECT count(*) FROM pg_attribute
WHERE attrelid = 'orders'::regclass AND attname = 'price'}), '0',
		"$case-hidden the new order column is still invisible");
}, qw(CRASH-04.transaction@first CRASH-10.repeated@retry CRASH-10.repeated@second));
publish('INSERT INTO payments (id) VALUES (6)');
check_payment($sub, 'sales', 6, 'CRASH-10.repeated@progress a later payment followed the second restart');
is(target(q{SELECT o.xmin = p.xmin AND o.xmin = a.xmin AND o.xmin = b.xmin
FROM orders o, payments p, pg_attribute a, pg_attribute b
WHERE o.id = 3 AND p.id = 5 AND a.attrelid = 'orders'::regclass AND a.attname = 'price'
  AND b.attrelid = 'payments'::regclass AND b.attname = 'settled'}), 't',
	'CRASH-04.transaction@atomic both columns and both inserts committed together');
is(target("$orders; $payments"), "1|3|7\n2|4|7\n3|5|9\n1|10|f\n2|20|f\n3|10|f\n4|40|f\n5|50|t\n6|10|f",
	'CRASH-10.repeated@rows one complete transaction after two interrupted replays');

publish(q{
ALTER TABLE orders RENAME price TO cost;
UPDATE orders SET cost = 12 WHERE id = 1;
ALTER TABLE stock ADD COLUMN available int DEFAULT 8;
INSERT INTO stock VALUES (2, 3);
INSERT INTO payments VALUES (7, 70, true)});
check_payment($sub, 'sales', 7, 'CRASH-10.repeated@next subsequent payment arrived once');
is(target('SELECT id, cost FROM orders ORDER BY id'), "1|12\n2|7\n3|9",
	'CRASH-10.repeated@rename the update used the renamed column');
is(target('TABLE stock ORDER BY id'), "1|8\n2|3",
	'CRASH-07.registration@next the recovered registration carries a migration and new row');
is(target("$orders; $payments"), publish("$orders; $payments"),
	'CRASH-04.transaction@next subsequent writes reach both recovered tables');
my $report = '\i tools/schema.sql';
is(target($report), publish($report), 'CRASH-10.repeated@schema registrations and definitions agree');
is(target(q{
SELECT apply_error_count, sync_table_error_count, confl_insert_exists, confl_update_missing
FROM pg_stat_subscription_stats WHERE subname = 'sales'}), '0|0|0|0',
	'CRASH-10.repeated@errors no apply errors, duplicate inserts or missing updates');

$sub->stop;
$pub->stop;
done_testing();
