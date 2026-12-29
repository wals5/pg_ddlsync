# Copyright (c) 2026, PostgreSQL Global Development Group

# PG19 needs every replica identity column to be published for UPDATE and
# DELETE. A generated value computed locally cannot serve as a key.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error = true)');
sub publish { return $pub->safe_psql('postgres', shift); }

publish(q{
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')});
my $marker = 0;
my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
my $register = q{SELECT ddlsync.register_table('orders')};
my $formula = 'total int GENERATED ALWAYS AS (qty * 10)';
my $full = 'ALTER TABLE orders REPLICA IDENTITY FULL';
my $default = 'ALTER TABLE orders REPLICA IDENTITY DEFAULT';
my $definition = q{
SELECT c.relreplident, (SELECT attgenerated FROM pg_attribute
                        WHERE attrelid=c.oid AND attname='total'),
       i.indnkeyatts, i.indkey, EXISTS (SELECT FROM ddlsync.managed_tables WHERE relid=c.oid)
FROM pg_class c JOIN pg_index i ON i.indrelid=c.oid
WHERE c.oid='orders'::regclass AND i.indisprimary};

sub progress
{
	my ($label) = @_;
	publish('INSERT INTO payments VALUES (' . ++$marker . ')');
	check_payment($sub, 'sales', $marker, $label);
}

sub reject
{
	my ($id, $sql) = @_;
	my $before = publish($events);
	my ($rc, undef, $err) = $pub->psql('postgres',
		"\\set VERBOSITY verbose\n$sql");
	ok($rc && $err =~ /0A000:.*replica identity.*generated column/i, "$id\@error")
	  or diag($err || "accepted $sql");
	is(publish($events), $before, "$id\@events");
	progress("$id\@progress");
}

sub both
{
	my ($label, $sql, $expected) = @_;
	is(publish($sql), $expected, "$label-pub");
	is($sub->safe_psql('postgres', $sql), $expected, "$label-sub");
}

sub writes
{
	my ($id, $expected) = @_;
	publish(q{
INSERT INTO orders(id,qty) VALUES (2,5),(4,8);
UPDATE orders SET id=3, qty=7 WHERE id=1;
DELETE FROM orders WHERE id=2});
	progress("$id\@retry");
	both("$id\@definition", $definition, $expected);
	both("$id\@rows", 'TABLE orders ORDER BY id', "3|7|70\n4|8|80");
	publish('DROP TABLE orders');
}

# Move total from the second key position to INCLUDE. The index still stores
# both columns, but only id is needed to identify an old row.
for my $case (
	['primary', '(id,total)', '', 'd|s|2|1 3|f',
		'ALTER TABLE orders DROP CONSTRAINT orders_pkey, ADD PRIMARY KEY (id) INCLUDE (total)',
		'd|s|1|1 3|t'],
	['index', '(id)', 'CREATE UNIQUE INDEX by_total ON orders(total);
		ALTER TABLE orders REPLICA IDENTITY USING INDEX by_total', 'i|s|1|1|f', $default, 'd|s|1|1|t'],
	['full', '(id)', $full, 'f|s|1|1|f', $default, 'd|s|1|1|t'])
{
	my ($key, $pk, $setup, $before, $repair, $after) = @$case;
	my $id = "MIX-28.$key";
	publish("CREATE TABLE orders(id int, qty int, $formula STORED NOT NULL, PRIMARY KEY $pk); $setup");
	reject($id, $register);
	is(publish($definition), $before, "$id\@unchanged-pub");
	is($sub->safe_psql('postgres', "SELECT to_regclass('orders') IS NULL"), 't', "$id\@unchanged-sub");
	publish("$repair; $register; INSERT INTO orders(id,qty) VALUES (1,4)");
	writes($id, $after);
}

my $virtual = "ALTER TABLE orders ADD $formula VIRTUAL";
publish("CREATE TABLE orders(id int PRIMARY KEY, qty int);
	$full; $register; INSERT INTO orders VALUES (1,4)");
reject('MIX-28.virtual', $virtual);
both('MIX-28.virtual@unchanged', "$definition; TABLE orders", "f||1|1|t\n1|4");
publish("$default; $virtual");
writes('MIX-28.virtual', 'd|v|1|1|t');

# An insert-only publication permits FULL. Even an unsubscribed publication
# can make the next UPDATE or DELETE fail on the publisher.
for my $case (
	['option', '', q{ALTER PUBLICATION p_biz SET (publish = 'insert, update')}, 'p_biz', 'f|f|t', 't|f|t'],
	['table', '', q{CREATE PUBLICATION p_extra FOR TABLE orders WITH (publish = 'delete')},
		'p_extra', '', 'f|t|t'],
	['add', q{CREATE PUBLICATION p_extra WITH (publish = 'delete')},
		'ALTER PUBLICATION p_extra ADD TABLE orders', 'p_extra', 'f|t|f', 'f|t|t'],
	['schema', q{CREATE PUBLICATION p_extra WITH (publish = 'update')},
		'ALTER PUBLICATION p_extra ADD TABLES IN SCHEMA public', 'p_extra', 't|f|f', 't|f|t'])
{
	my ($key, $setup, $change, $name, $before, $after) = @$case;
	my $id = "MIX-29.$key";
	my $membership = qq{
SELECT pubupdate, pubdelete, EXISTS (SELECT FROM pg_publication_tables
    WHERE pubname='$name' AND schemaname='public' AND tablename='orders')
FROM pg_publication WHERE pubname='$name'};
	publish(qq{
ALTER PUBLICATION p_biz SET (publish = 'insert');
CREATE TABLE orders(id int PRIMARY KEY, qty int, $formula STORED);
$full; $register;
INSERT INTO orders(id,qty) VALUES (1,4);
$setup});
	reject($id, $change);
	is(publish($membership), $before, "$id\@publication");
	both("$id\@unchanged", "$definition; TABLE orders", "f|s|1|1|t\n1|4|40");
	publish("$default; $change");
	is(publish($membership), $after, "$id\@membership");
	publish(q{ALTER PUBLICATION p_biz SET (publish = 'insert, update, delete, truncate')});
	writes($id, 'd|s|1|1|t');
	publish('DROP PUBLICATION p_extra') if $name eq 'p_extra';
}

# Neither the publication nor the key change may rely on the other's
# uncommitted state. Check both orders with a pre-existing snapshot.
for my $first (qw(option key))
{
	my $id = "CON-15.$first";
	publish(qq{
ALTER PUBLICATION p_biz SET (publish='insert');
CREATE TABLE orders(id int PRIMARY KEY, qty int, $formula STORED);
$register;
INSERT INTO orders(id,qty) VALUES (1,4)});
	progress("$id\@ready");
	my $enable = q{ALTER PUBLICATION p_biz SET (publish='insert,update')};
	my ($one, $two) = $first eq 'option' ? ($enable, $full) : ($full, $enable);
	my $holder = $pub->background_psql('postgres');
	my $waiting = $pub->background_psql('postgres', on_error_stop => 0);
	my $pid = $holder->query_safe('SELECT pg_backend_pid()');
	$waiting->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
	my $other = $waiting->query_safe('SELECT pg_backend_pid()');
	$holder->query_safe("BEGIN; $one");
	$waiting->query_until(qr/starting/, "\\echo starting\n/* $id */ $two;\n");
	my $blocked = "$pid = ANY(pg_blocking_pids($other))";
	$pub->poll_query_until('postgres', qq{
SELECT $blocked OR (state LIKE 'idle%' AND query LIKE '/* $id */%')
FROM pg_stat_activity WHERE pid=$other}) or die "$id stalled";
	is(publish("SELECT $blocked"), 't', "$id\@wait");
	$holder->query_safe('COMMIT');
	my $result = $waiting->query(q{\echo :SQLSTATE :LAST_ERROR_MESSAGE});
	like($result, qr/0A000 .*replica identity.*generated column/i, "$id\@error");
	$waiting->query('COMMIT');
	$waiting->quit;
	$holder->quit;
	progress("$id\@progress");
	is(publish(q{SELECT pubupdate FROM pg_publication WHERE pubname='p_biz'}),
		$first eq 'option' ? 't' : 'f', "$id\@publication");
	both("$id\@key", $definition, ($first eq 'option' ? 'd' : 'f') . '|s|1|1|t');
	publish("$default; ALTER PUBLICATION p_biz SET (publish='insert,update,delete,truncate')");
	writes($id, 'd|s|1|1|t');
}

# Replay splits ADD COLUMN and the final replica identity into two events.
# Only the completed transaction has to be publishable on the relay.
$sub->safe_psql('postgres', 'CREATE PUBLICATION onward FOR ALL TABLES');
publish("CREATE TABLE orders(id int PRIMARY KEY, qty int); $full; $register;
	INSERT INTO orders VALUES (1,4)");
progress('MIX-30.switch@ready');
my $start = $sub->safe_psql('postgres', $events);
publish("ALTER TABLE orders ADD $formula STORED, REPLICA IDENTITY DEFAULT;
	UPDATE orders SET qty=6 WHERE id=1");
progress('MIX-30.switch@progress');
is($sub->safe_psql('postgres', $events) - $start, 2, 'MIX-30.switch@forwarded');
both('MIX-30.switch@definition', $definition, 'd|s|1|1|t');
both('MIX-30.switch@rows', 'TABLE orders', '1|6|60');

# An insert-only origin can send a key that the relay cannot publish.
# The first key stays invalid. The second is temporarily invalid and
# then repaired, so remembering only the last table would miss the first.
publish(q{CREATE TABLE prices(id int PRIMARY KEY, qty int);
ALTER TABLE prices REPLICA IDENTITY FULL;
SELECT ddlsync.register_table('prices');
INSERT INTO prices VALUES (1,9)});
progress('MIX-30.stop@ready');
$start = $sub->safe_psql('postgres', $events);
publish("ALTER PUBLICATION p_biz SET (publish='insert');
	BEGIN; $full; ALTER TABLE prices ADD $formula STORED, REPLICA IDENTITY DEFAULT; COMMIT");
my $state = q{SELECT NOT subenabled FROM pg_subscription WHERE subname='sales'};
$sub->poll_query_until('postgres', "SELECT ($state) OR EXISTS
	(SELECT FROM pg_class WHERE oid='orders'::regclass AND relreplident='f')")
  or die 'relay did not finish the key change';
is($sub->safe_psql('postgres', $state), 't', 'MIX-30.stop@disabled');
ok($sub->log_contains(qr/replica identity.*generated column/i), 'MIX-30.stop@error');
is($sub->safe_psql('postgres', $events), $start, 'MIX-30.stop@events');
is($sub->safe_psql('postgres', $definition), 'd|s|1|1|t', 'MIX-30.stop@unchanged');
is($sub->safe_psql('postgres', 'TABLE prices'), '1|9', 'MIX-30.stop@second');
$sub->safe_psql('postgres', q{ALTER PUBLICATION onward SET (publish='insert')});
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales ENABLE')
  if $sub->safe_psql('postgres', $state) eq 't';
publish('INSERT INTO orders(id,qty) VALUES (2,8)');
progress('MIX-30.stop@retry');
both('MIX-30.stop@definition', $definition, 'f|s|1|1|t');
both('MIX-30.stop@rows', 'TABLE orders ORDER BY id', "1|6|60\n2|8|80");

both('MIX-30.stop@prices', 'TABLE prices', '1|9|90');

$sub->stop;
$pub->stop;
done_testing();
