# Copyright (c) 2026, PostgreSQL Global Development Group

# A sender can advertise p_ddl even when the subscriber has no channel mapping.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use t::DDLSync qw(wait_ready wait_channel);
use Test::More;

my $pub = PostgreSQL::Test::Cluster->new('pub');
my $sub = PostgreSQL::Test::Cluster->new('sub');
for my $node ($pub, $sub)
{
	$node->init(allows_streaming => 'logical');
	$node->append_conf('postgresql.conf',
		"shared_preload_libraries = 'pg_ddlsync'");
	$node->start;
	$node->safe_psql(
		'postgres', q{
CREATE EXTENSION pg_ddlsync;
CREATE TABLE orders (id int PRIMARY KEY);
});
}

my $connstr = $pub->connstr . ' dbname=postgres';
$pub->safe_psql('postgres', 'CREATE PUBLICATION p_biz FOR TABLE orders; INSERT INTO orders VALUES (0)');
$sub->safe_psql(
	'postgres', qq{
CREATE SUBSCRIPTION sub_biz CONNECTION '$connstr'
    PUBLICATION p_biz WITH (streaming = off);
});
wait_ready($pub, $sub, 'sub_biz');

is($sub->safe_psql('postgres', 'SELECT id FROM orders'), '0',
	'JOIN-03.initial-copy@history native initial copy includes the historical order');

my $mapping = q{
SELECT srrelid::regclass, srsubstate FROM pg_subscription_rel
WHERE srsubid = (SELECT oid FROM pg_subscription WHERE subname = 'sub_biz')
ORDER BY srrelid::regclass::text};
my $id = 0;
for my $action ('ADD', 'SET')
{
	my $key = lc $action;
	my $attach_case = "START-05.$key-publication";
	my $reject = "START-06.attach-without-refresh";
	my $pubs = $action eq 'ADD' ? 'p_ddl' : 'p_biz, p_ddl';
	my $attach = "ALTER SUBSCRIPTION sub_biz $action PUBLICATION $pubs";
	my $remove = $action eq 'ADD' ? 'DROP PUBLICATION p_ddl' : 'SET PUBLICATION p_biz';
	my $detach = "ALTER SUBSCRIPTION sub_biz $remove";
	my $empty = $action eq 'ADD' ? 'ROUTE-20.empty-drop' : 'ROUTE-20.empty-set';
	my ($ret, $stdout, $stderr) =
	  $sub->psql('postgres', "$attach WITH (refresh = false)");
	isnt($ret, 0, "$reject\@$key-reject rejects $action without a refresh");
	like($stderr, qr/refresh.*p_ddl|p_ddl.*refresh/i,
		"$reject\@$key-error explains the refresh requirement");
	is($sub->safe_psql('postgres',
			"SELECT subpublications FROM pg_subscription WHERE subname = 'sub_biz'"),
		'{p_biz}', "$reject\@$key-publications rejection preserves the original publications");
	is($sub->safe_psql('postgres', $mapping), 'orders|r',
		"$reject\@$key-mapping rejection preserves the original table mapping");

	$id++;
	my $cutoff = $pub->safe_psql('postgres', "SELECT pg_current_wal_insert_lsn();
INSERT INTO orders (id) VALUES ($id)");
	$pub->wait_for_catchup('sub_biz');
	is($sub->safe_psql('postgres', "SELECT id FROM orders WHERE id = $id"),
		$id, "$reject\@$key-next native replication still works after rejected $action");

	# If this regresses, detach before retrying to avoid a duplicate ADD.
	if ($ret == 0)
	{
		$sub->safe_psql('postgres', "$detach WITH (ddlsync_cutoff = '$cutoff')");
		wait_ready($pub, $sub, 'sub_biz');
	}

	# Retry with the default refresh. The second attachment also exercises a
	# channel containing historical rows from the first registration.
	$sub->safe_psql('postgres', "$attach WITH (ddlsync_cutoff = '$cutoff')");
	wait_channel($pub, $sub, 'sub_biz');
	is($sub->safe_psql('postgres', $mapping),
		"ddlsync.ddl_channel|r\norders|r", "$attach_case\@ready makes the channel READY");

	# An empty registry cannot rule out a registration still in transit.
	my ($rc, undef, $err) = $sub->psql('postgres', "\\set VERBOSITY verbose\n$detach");
	ok($rc && $err =~ /55000:.*changing publications requires ddlsync_cutoff/,
		"$empty\@missing cannot detach before the first registration without a cutoff") or diag($err);
	BAIL_OUT("lost the channel before registration") unless $rc;

	my $column = "amount_$id";
	$id++;
	$pub->safe_psql(
		'postgres', qq{
SELECT ddlsync.register_table('orders');
BEGIN;
ALTER TABLE orders ADD COLUMN $column int;
INSERT INTO orders (id, $column) VALUES ($id, 42);
COMMIT;
});
	$pub->wait_for_catchup('sub_biz');
	is($sub->safe_psql('postgres',
			"SELECT count(*) FROM ddlsync.managed_tables WHERE relid = 'orders'::regclass"),
		'1', "$attach_case\@registered delivers the registration");
	is($sub->safe_psql('postgres',
			"SELECT count(*), count(*) FILTER (WHERE id = 0),
			        max($column) FILTER (WHERE id = $id) FROM orders"),
		($id + 1) . '|1|42', "$attach_case\@rows keeps old rows and delivers the new column");

	is($sub->safe_psql('postgres', "SELECT id, $column FROM orders ORDER BY id"),
		"0|\n1|\n2|42", 'JOIN-03.initial-copy@rows preserves copied and live rows once')
	  if $action eq 'ADD';

	$cutoff = $pub->safe_psql('postgres', 'SELECT pg_current_wal_insert_lsn()');
	$pub->safe_psql('postgres', "SELECT ddlsync.unregister_table('orders')");
	$pub->wait_for_catchup('sub_biz');
	$sub->safe_psql('postgres', "$detach WITH (ddlsync_cutoff = '$cutoff')");
	wait_ready($pub, $sub, 'sub_biz');
	is($sub->safe_psql('postgres', $mapping), 'orders|r',
		"$empty\@detached removal after unregistration preserves the native mapping");
}

$sub->stop;
$pub->stop;
done_testing();
