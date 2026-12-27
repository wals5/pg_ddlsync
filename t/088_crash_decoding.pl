# Copyright (c) 2026, PostgreSQL Global Development Group

# Interrupt replication on either side of the durable commit boundary.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(durable_node subscribe check_payment);

my $pub = durable_node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES', config => q{
wal_sender_timeout = 0
logical_decoding_work_mem = '64kB'});
my $sub = durable_node('sub');
sub publish { return $pub->safe_psql('postgres', shift); }
sub target { return $sub->safe_psql('postgres', shift); }

subscribe($pub, $sub, 'sales', undef, 'WITH (synchronous_commit = on)');
publish(q{
CREATE TABLE orders (id int PRIMARY KEY);
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('payments');
INSERT INTO orders VALUES (1)});
$pub->wait_for_catchup('sales');

# Suppress status reports and timeout-driven requests for feedback. A payment
# in the migration itself proves that apply committed before we stop B.
$sub->append_conf('postgresql.conf', q{
wal_receiver_status_interval = 0
wal_receiver_timeout = 0});
$sub->restart;
publish(q{
BEGIN;
ALTER TABLE orders ADD COLUMN qty int DEFAULT 3;
INSERT INTO orders VALUES (2, 4);
INSERT INTO payments VALUES (1);
COMMIT});
check_payment($sub, 'sales', 1, 'CRASH-05.feedback@commit payment committed with the migration');
my $rows = 'SELECT * FROM orders ORDER BY id; SELECT * FROM payments ORDER BY id';
is(target($rows), "1|3\n2|4\n1", 'CRASH-05.feedback@visible B sees the new column and both writes');
my $origin = q{SELECT pg_replication_origin_progress('pg_' || oid, true)
FROM pg_subscription WHERE subname = 'sales'};
my $applied = target($origin);
my $pending = qq{SELECT confirmed_flush_lsn < '$applied'::pg_lsn
FROM pg_replication_slots WHERE slot_name = 'sales'};
is(publish($pending), 't', 'CRASH-05.feedback@gap durable origin is ahead of the slot')
  or die 'missed the feedback window';
$sub->stop('immediate');
$pub->poll_query_until('postgres',
	q{SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sales'})
  or die 'sales did not disconnect';
is(publish($pending), 't', 'CRASH-05.feedback@offline no final acknowledgement reached the sender');
$sub->append_conf('postgresql.conf', "wal_receiver_status_interval = '1s'");
$sub->start;
is(target($origin), $applied, 'CRASH-05.feedback@origin recovery retained the durable origin');
publish('UPDATE orders SET qty = qty + 1 WHERE id = 2; INSERT INTO payments VALUES (2)');
check_payment($sub, 'sales', 2, 'CRASH-05.feedback@next payment after the first update arrived once');
$pub->wait_for_catchup('sales');
is(publish($pending), 'f', 'CRASH-05.feedback@resumed feedback reached the recovered commit');
my $before = "1|3\n2|5\n1\n2";
is(target($rows), $before, 'CRASH-05.feedback@rows historical default, insert and update survived');
is(target(q{SELECT apply_error_count, confl_insert_exists, confl_update_missing
FROM pg_stat_subscription_stats WHERE subname = 'sales'}), '0|0|0',
	'CRASH-05.feedback@errors no replay error, duplicate insert or missing update');

# Identify this open transaction by the XID in its slot's spill file.
my $batch = q{
ALTER TABLE orders ADD COLUMN payload text;
INSERT INTO orders SELECT i, 7, lpad(i::text, 1024, 'x') FROM generate_series(3, 2002) i;
INSERT INTO payments VALUES (4)};
my $writer = $pub->background_psql('postgres');
my $xid = $writer->query_safe("BEGIN; $batch; SELECT pg_current_xact_id()");
ok($pub->poll_query_until('postgres', qq{SELECT EXISTS (SELECT FROM pg_ls_replslotdir('sales')
WHERE name LIKE 'xid-$xid-%.spill' AND size > 0)}),
	'CRASH-06.spill@xid the open transaction spilled to disk')
  or die "transaction $xid did not spill";
is(target($rows), $before, 'CRASH-06.spill@pending unfinished batch is invisible on B');
$pub->stop('immediate');
eval { $writer->quit; };    # The crash closed this connection.
$pub->start;
is(publish($rows), $before, 'CRASH-06.spill@rollback recovery discarded the column and writes on A');
publish('INSERT INTO payments VALUES (3)');
check_payment($sub, 'sales', 3, 'CRASH-06.spill@reconnect the original subscription resumed');
is(target($rows), "$before\n3", 'CRASH-06.spill@unchanged no aborted changes arrived on B');
publish("BEGIN; $batch; COMMIT");
check_payment($sub, 'sales', 4, 'CRASH-06.spill@commit payment in the retried transaction arrived once');
my $state = q{
SELECT count(*), count(*) FILTER (WHERE id BETWEEN 3 AND 2002 AND qty = 7
    AND payload = lpad(id::text, 1024, 'x')), count(*) FILTER (WHERE payload IS NULL AND
    (id, qty) IN ((1, 3), (2, 5))) FROM orders;
SELECT relid::text FROM ddlsync.managed_tables ORDER BY 1;
SELECT * FROM payments ORDER BY id};
my $expected = "2002|2000|2\norders\npayments\n1\n2\n3\n4";
is(publish($state), $expected, 'CRASH-06.spill@source A retained both registrations and every row');
is(target($state), $expected, 'CRASH-06.spill@retry B applied the entire migration and batch once');
publish(q{
ALTER TABLE orders RENAME COLUMN payload TO note;
UPDATE orders SET note = 'updated' WHERE id = 2002;
INSERT INTO payments VALUES (5)});
check_payment($sub, 'sales', 5, 'CRASH-06.spill@next payment after the rename arrived once');
is(target('SELECT note FROM orders WHERE id = 2002'), 'updated',
	'CRASH-06.spill@update a later migration and update use the retried column');
is(publish(q{SELECT count(*) FROM pg_ls_replslotdir('sales') WHERE name LIKE 'xid-%.spill'}),
	'0', 'CRASH-06.spill@cleanup no spill files remain after retry');
is(target('\i tools/schema.sql'), publish('\i tools/schema.sql'),
	'CRASH-06.spill@schema definitions agree after both recoveries');

$sub->stop;
$pub->stop;
done_testing();
