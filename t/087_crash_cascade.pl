# Copyright (c) 2026, PostgreSQL Global Development Group

# Leave C running while B crashes between a payment update and an ALTER.
# Both hops must resume in place, even when A also needs crash recovery.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(durable_node subscribe wait_apply_lock check_payment);

my $publication = 'CREATE PUBLICATION p_biz FOR ALL TABLES';
my $a = durable_node('a', $publication);
my $b = durable_node('b', $publication);
my $c = durable_node('c');
my @links = ([$a, $b, 'ab'], [$b, $c, 'bc']);
subscribe(@$_, undef, 'WITH (synchronous_commit = on)') for @links;
sub publish { return $a->safe_psql('postgres', shift); }

publish(q{
CREATE TABLE orders (id int PRIMARY KEY);
CREATE TABLE payments (id int PRIMARY KEY, amount int DEFAULT 0);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES (0);
INSERT INTO payments VALUES (0, 0)});
check_payment($_->[1], $_->[2], 0) for @links;

my $rows = 'TABLE orders ORDER BY id; TABLE payments ORDER BY id';
my $report = '\i tools/schema.sql';
my $events = q{SELECT event_id, origin_node, op_type, schema_name, table_name, ddl_sql
FROM ddlsync.ddl_channel ORDER BY event_id};
my $origin = q{FROM pg_subscription s
JOIN pg_replication_origin_status ON external_id = 'pg_' || s.oid
WHERE subenabled AND subslotname = subname};

for my $id (1, 2)
{
	my $both = $id == 2;
	my $case = $both ? 'CRASH-09.both' : 'CRASH-08.relay';
	my $column = $both ? 'tax' : 'fee';
	my $before = publish($rows);
	my %positions = map {
		$_->name => $_->safe_psql('postgres', "SELECT s.oid, remote_lsn $origin")
	} ($b, $c);
	my $reader = $b->background_psql('postgres');
	my $blocker = $reader->query_safe('BEGIN; SELECT pg_backend_pid() FROM orders WHERE id = 0');
	publish(qq{
BEGIN;
UPDATE payments SET amount = amount + 1 WHERE id = 0;
ALTER TABLE orders ADD COLUMN $column int DEFAULT $id;
INSERT INTO orders (id, $column) VALUES ($id, $id + 10);
INSERT INTO payments (id) VALUES ($id);
COMMIT});
	my $pid = wait_apply_lock($b, 'ab', 'orders');
	# The old row's xmax identifies the worker that already updated it.
	is($b->safe_psql('postgres', qq{
SELECT $blocker = ANY(pg_blocking_pids($pid)) AND p.xmax = a.backend_xid
FROM payments p, pg_stat_activity a WHERE p.id = 0 AND a.pid = $pid}),
		't', "$case\@wait the reader blocks the same worker that updated payments")
	  or die 'apply did not stop between the update and the ALTER';
	is($reader->query_safe($rows), $before, "$case\@pending-b no partial work visible on B");
	is($c->safe_psql('postgres', $rows), $before, "$case\@pending-c no partial work reached C");
	my $committed = $both
	  ? "0|1|2\n1|12|2\n2|1|12\n0|2\n1|0\n2|0\n11|0"
	  : "0|1\n1|11\n0|1\n1|0";
	is(publish(qq{
SELECT count(*) FROM ddlsync.ddl_channel e JOIN payments p ON p.xmin = e.xmin
WHERE p.id = $id AND e.op_type = 'ddl' AND e.table_name = 'orders'}),
		'1', "$case\@captured A committed one orders event with the payment");
	my $history = publish($events);
	my $schema = publish($report);

	$b->stop('immediate');
	eval { $reader->quit; };    # The crash closed this session.
	$a->stop('immediate') if $both;
	$a->start if $both;
	$b->start;

	is(publish($rows), $committed, "$case\@source committed rows survived on A");
	is(publish($events), $history, "$case\@history committed events survived on A");
	for my $link (@links)
	{
		my ($pub, $sub, $name) = @$link;
		my $node = $sub->name;
		check_payment($sub, $name, $id, "$case\@payment-$node pending payment arrived once");
		my ($oid, $lsn) = split /\|/, $positions{$node};
		my $applied = $sub->safe_psql('postgres', qq{
SELECT remote_lsn $origin AND subname = '$name' AND s.oid = $oid AND remote_lsn > '$lsn'});
		isnt($applied, '', "$case\@origin-$node original subscription advanced")
		  or die "$name lost its original position";
		ok($pub->poll_query_until('postgres', qq{
SELECT NOT temporary AND confirmed_flush_lsn >= '$applied'
FROM pg_replication_slots JOIN pg_stat_replication ON active_pid = pid
WHERE slot_name = '$name' AND application_name = '$name'}),
			"$case\@slot-$name original slot acknowledged the transaction");
		is($sub->safe_psql('postgres', $rows), $committed, "$case\@rows-$node both tables match A");
		is($sub->safe_psql('postgres', $report), $schema,
			"$case\@schema-$node definitions and registrations match A");
		is($sub->safe_psql('postgres', qq{
SELECT p.xmin = m.xmin AND p.xmin = o.xmin AND p.xmin = a.xmin
FROM payments p, payments m, orders o, pg_attribute a
WHERE p.id = 0 AND m.id = $id AND o.id = $id
  AND a.attrelid = 'orders'::regclass AND a.attname = '$column'}),
			't', "$case\@atomic-$node update, column and both inserts committed together");
	}
	is($b->safe_psql('postgres', $events), $history,
		"$case\@relay B forwarded each original event once");
	is($c->safe_psql('postgres', $events), '', "$case\@leaf C did not forward events");

	my $marker = 10 + $id;
	publish("UPDATE orders SET $column = $column + 1 WHERE id = $id;
INSERT INTO payments (id) VALUES ($marker)");
	for my $link (@links)
	{
		my (undef, $sub, $name) = @$link;
		my $node = $sub->name;
		check_payment($sub, $name, $marker, "$case\@marker-$node later payment arrived once");
		is($sub->safe_psql('postgres', "SELECT $column FROM orders WHERE id = $id"),
			$marker + 1, "$case\@next-$node fresh update uses the recovered column");
	}
}

$_->stop for ($c, $b, $a);
done_testing();
