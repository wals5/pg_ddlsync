# Copyright (c) 2026, PostgreSQL Global Development Group

# Apply restarts with the new publication names. Do not let old channel
# events for reports match before the new subscriber has enrolled the table.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe wait_channel);

my $orders = 'CREATE TABLE orders (id int PRIMARY KEY)';
my $reports = 'CREATE TABLE reports (id int PRIMARY KEY)';
my $a = node('a', "$orders; $reports;
CREATE PUBLICATION p_old FOR TABLE orders;
CREATE PUBLICATION p_new FOR TABLE reports");
my $b = node('b', $orders);
my $c = node('c', $reports);
subscribe($a, $b, 'ab', 'p_ddl, p_old', 'WITH (disable_on_error = true)');
subscribe($a, $c, 'ac', 'p_ddl, p_new');
sub publish { return $a->safe_psql('postgres', shift); }
sub target { return $b->safe_psql('postgres', shift); }

my $change = 'ALTER SUBSCRIPTION ab';
my $add = "$change ADD PUBLICATION p_new";
my $set = "$change SET PUBLICATION p_ddl, p_old, p_new";
my $pubs = "SELECT subpublications FROM pg_subscription WHERE subname = 'ab'";
sub rejected
{
	my ($sql, $message, $label) = @_;
	my ($rc, undef, $err) = $b->psql('postgres', "\\set VERBOSITY verbose\n$sql");
	ok($rc && $err =~ /55000:/ && $err =~ $message, $label) or diag($err);
	BAIL_OUT("premature expansion: $sql") unless $rc;
}

rejected($add, qr/requires ddlsync_cutoff/,
	'ROUTE-22.join@empty an empty registry does not prove there is no backlog');
rejected("$change SET PUBLICATION p_ddl, p_new", qr/requires ddlsync_cutoff/,
	'ROUTE-22.join@replace a same-size replacement still needs a cutoff');
target("$change SET PUBLICATION p_old, p_ddl");
wait_channel($a, $b, 'ab');
is(target($pubs), '{p_old,p_ddl}', 'ROUTE-22.join@reorder reordering keeps the same membership');

publish(q{
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('reports');
INSERT INTO orders VALUES (1);
INSERT INTO reports VALUES (1)});
$a->wait_for_catchup($_) for qw(ab ac);

my $reader = $b->background_psql('postgres');
$reader->query_safe('BEGIN; SELECT * FROM orders FOR UPDATE');
publish('UPDATE orders SET id = 2');
ok($b->poll_query_until('postgres', q{
SELECT EXISTS (SELECT FROM pg_stat_subscription
 WHERE subname = 'ab' AND cardinality(pg_blocking_pids(pid)) > 0)}),
	'ROUTE-22.join@blocked apply waits on the old route') or die 'worker did not wait';
publish(q{
ALTER TABLE reports ADD COLUMN n int DEFAULT 7;
INSERT INTO reports VALUES (3, 8)});
$a->wait_for_catchup('ac');
is($c->safe_psql('postgres', 'TABLE reports ORDER BY id'), "1|7\n3|8",
	'ROUTE-22.join@source the existing destination received the migration');
target('CREATE TABLE reports (id int PRIMARY KEY, n int DEFAULT 7)');
my $cutoff = $a->lsn('insert');
my $option = "ddlsync_cutoff = '$cutoff'";
for my $case (['add', $add], ['set', $set])
{
	my ($key, $sql) = @$case;
	rejected($sql, qr/requires ddlsync_cutoff/,
		"ROUTE-22.$key\@missing reject expansion without a cutoff");
	rejected("$sql WITH ($option)", qr/has not reached ddlsync_cutoff/,
		"ROUTE-22.$key\@behind reject expansion with pending work");
}
rejected("$change SET PUBLICATION p_old, p_ddl WITH ($option)", qr/has not reached ddlsync_cutoff/,
	'ROUTE-22.join@retry-behind validate an explicit cutoff even when retrying the same list');
is(target($pubs), '{p_old,p_ddl}', 'ROUTE-22.join@names original publication list is intact');
is(target("SELECT count(*) FROM pg_subscription_rel WHERE srrelid = 'reports'::regclass"),
	'0', 'ROUTE-22.join@mapping the failed changes did not start a copy');

$reader->query_safe('ROLLBACK');
$reader->quit;
publish('INSERT INTO orders VALUES (9)');
$b->poll_query_until('postgres', 'SELECT EXISTS (SELECT FROM orders WHERE id = 9)')
  or die 'old route did not drain';
is(target('TABLE orders ORDER BY id'), "2\n9",
	'ROUTE-22.join@drained the old route delivers its update and marker');
rejected("$add WITH ($option, refresh = false)", qr/refresh/,
	'ROUTE-22.join@refresh cannot add a route without refreshing the mappings');
target("$add WITH ($option)");
wait_channel($a, $b, 'ab');
is(target('TABLE reports ORDER BY id'), "1|7\n3|8",
	'ROUTE-22.join@copied initial copy includes the historical backfill');
target("$set WITH ($option)");
wait_channel($a, $b, 'ab');
is(target('TABLE reports ORDER BY id'), "1|7\n3|8",
	'ROUTE-22.join@retry a SET retry with the same cutoff does not copy rows twice');
publish(q{
SELECT ddlsync.refresh_table('reports');
ALTER TABLE reports ADD COLUMN tax int DEFAULT 4;
INSERT INTO reports VALUES (4, 8, 5)});
$a->wait_for_catchup($_) for qw(ab ac);
for my $node ($b, $c)
{
	my $name = $node->name;
	is($node->safe_psql('postgres', 'TABLE reports ORDER BY id'), "1|7|4\n3|8|4\n4|8|5",
		"ROUTE-22.join\@rows-$name fresh DDL and writes apply once");
}
is(target(q{SELECT subenabled, apply_error_count, sync_table_error_count
FROM pg_subscription s JOIN pg_stat_subscription_stats e ON s.oid = e.subid
WHERE s.subname = 'ab'}), 't|0|0',
	'ROUTE-22.join@errors the expanded subscription stays enabled without errors');

$_->stop for ($c, $b, $a);
done_testing();
