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
CREATE PUBLICATION p_new FOR TABLE reports;
CREATE PUBLICATION p_extra FOR TABLE reports");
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
	my ($node, $sql, $message, $label) = @_;
	my ($rc, undef, $err) = $node->psql('postgres', "\\set VERBOSITY verbose\n$sql");
	ok($rc && $err =~ /55000:/ && $err =~ $message, $label) or diag($err);
	BAIL_OUT("premature expansion: $sql") unless $rc;
}

rejected($b, $add, qr/requires ddlsync_cutoff/,
	'ROUTE-22.join@empty an empty registry does not prove there is no backlog');
rejected($b, "$change SET PUBLICATION p_ddl, p_new", qr/requires ddlsync_cutoff/,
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

# D joined both tables through native replication after registration.
# Even adding only the channel will now expose earlier DDL to its worker.
my $d = node('d', "$orders; $reports");
subscribe($a, $d, 'ad', 'p_old, p_new', 'WITH (streaming = off, disable_on_error = true)');
my @readers = map { $_->background_psql('postgres') } ($b, $d);
$_->query_safe('BEGIN; SELECT * FROM orders FOR UPDATE') for @readers;
publish('UPDATE orders SET id = 2');
for my $node ($b, $d)
{
	my $name = $node->name;
	ok($node->poll_query_until('postgres', q{
SELECT EXISTS (SELECT FROM pg_stat_subscription WHERE cardinality(pg_blocking_pids(pid)) > 0)}),
		"ROUTE-22.join\@blocked-$name apply waits on the old route") or die 'worker did not wait';
}
publish(q{
ALTER TABLE reports ADD COLUMN n int DEFAULT 7;
INSERT INTO reports VALUES (3, 8)});
$a->wait_for_catchup('ac');
is($c->safe_psql('postgres', 'TABLE reports ORDER BY id'), "1|7\n3|8",
	'ROUTE-22.join@source the existing destination received the migration');
target('CREATE TABLE reports (id int PRIMARY KEY, n int DEFAULT 7)');
$d->safe_psql('postgres', 'ALTER TABLE reports ADD COLUMN n int DEFAULT 7');
my $cutoff = $a->lsn('insert');
my $option = "ddlsync_cutoff = '$cutoff'";
my $attach = 'ALTER SUBSCRIPTION ad ADD PUBLICATION p_ddl';
my $attach_set = 'ALTER SUBSCRIPTION ad SET PUBLICATION p_old, p_new, p_ddl';
for my $case (['add', $b, $add], ['set', $b, $set],
	['attach-add', $d, $attach], ['attach-set', $d, $attach_set],
	['both-add', $d, "$attach, p_extra"], ['both-set', $d, "$attach_set, p_extra"])
{
	my ($key, $node, $sql) = @$case;
	rejected($node, $sql, qr/requires ddlsync_cutoff/,
		"ROUTE-22.$key\@missing reject expansion without a cutoff");
	rejected($node, "$sql WITH ($option)", qr/has not reached ddlsync_cutoff/,
		"ROUTE-22.$key\@behind reject expansion with pending work");
}
rejected($b, "$change SET PUBLICATION p_old, p_ddl WITH ($option)", qr/has not reached ddlsync_cutoff/,
	'ROUTE-22.join@retry-behind validate an explicit cutoff even when retrying the same list');
is(target($pubs), '{p_old,p_ddl}', 'ROUTE-22.join@names original publication list is intact');
is(target("SELECT count(*) FROM pg_subscription_rel WHERE srrelid = 'reports'::regclass"),
	'0', 'ROUTE-22.join@mapping the failed changes did not start a copy');

is($d->safe_psql('postgres', 'SELECT subpublications FROM pg_subscription'), '{p_old,p_new}',
	'ROUTE-22.join@native rejection preserves the native subscription');
for my $reader (@readers)
{
	$reader->query_safe('ROLLBACK');
	$reader->quit;
}
publish('INSERT INTO orders VALUES (9)');
for my $node ($b, $d)
{
	my $name = $node->name;
	$node->poll_query_until('postgres', 'SELECT EXISTS (SELECT FROM orders WHERE id = 9)')
	  or die "old route to $name did not drain";
	is($node->safe_psql('postgres', 'TABLE orders ORDER BY id'), "2\n9",
		"ROUTE-22.join\@drained-$name the old route delivers its update and marker");
}
$d->safe_psql('postgres', "$attach WITH ($option)");
wait_channel($a, $d, 'ad');
is($d->safe_psql('postgres', 'TABLE reports ORDER BY id'), "1|7\n3|8",
	'ROUTE-22.join@attached native replication drains before attaching the channel');
rejected($b, "$add WITH ($option, refresh = false)", qr/refresh/,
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
SELECT ddlsync.refresh_table('orders');
SELECT ddlsync.refresh_table('reports');
ALTER TABLE reports ADD COLUMN tax int DEFAULT 4;
INSERT INTO reports VALUES (4, 8, 5)});
$a->wait_for_catchup($_) for qw(ab ac ad);
for my $node ($b, $c, $d)
{
	my $name = $node->name;
	is($node->safe_psql('postgres', 'TABLE reports ORDER BY id'), "1|7|4\n3|8|4\n4|8|5",
		"ROUTE-22.join\@rows-$name fresh DDL and writes apply once");
}
for my $node ($b, $d)
{
	my $name = $node->name;
	is($node->safe_psql('postgres', q{
SELECT subenabled, apply_error_count, sync_table_error_count, (SELECT count(*) FROM ddlsync.managed_tables)
FROM pg_subscription s JOIN pg_stat_subscription_stats e ON s.oid = e.subid}), 't|0|0|2',
		"ROUTE-22.join\@errors-$name both tables registered without apply or copy errors");
}

$_->stop for ($d, $c, $b, $a);
done_testing();
