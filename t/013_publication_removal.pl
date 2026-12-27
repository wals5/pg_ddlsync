# Copyright (c) 2026, PostgreSQL Global Development Group

# Removing a publication must preserve both queued changes and future routes.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe publication_cutoff);

my $tables = q{
CREATE TABLE orders (id int PRIMARY KEY);
CREATE TABLE reports (id int PRIMARY KEY);
CREATE TABLE archive (id int PRIMARY KEY);
};
my $pub = node('pub', $tables . q{
CREATE PUBLICATION p_biz FOR TABLE orders;
CREATE PUBLICATION p_reports FOR TABLE archive;
CREATE PUBLICATION p_overlap FOR TABLE reports, archive;
});
my $sub = node('sub', $tables);
subscribe($pub, $sub, 'sub_routes', 'p_ddl, p_biz, p_overlap');
$pub->safe_psql('postgres', q{
SELECT ddlsync.register_table('orders');
SELECT ddlsync.register_table('reports');
ALTER TABLE reports ADD COLUMN memo text;
INSERT INTO reports VALUES (1, 'start');
});
$pub->wait_for_catchup('sub_routes');

my $managed = q{SELECT relid::regclass FROM ddlsync.managed_tables
ORDER BY relid::regclass::text};
my $state = q{SELECT srsubstate FROM pg_subscription_rel
WHERE srrelid = 'reports'::regclass};
my $change = 'ALTER SUBSCRIPTION sub_routes';
sub wait_for_publications
{
	my ($condition) = @_;
	$sub->wait_for_subscription_sync($pub, 'sub_routes');
	$pub->poll_query_until('postgres', qq{
SELECT $condition FROM pg_stat_activity
WHERE application_name = 'sub_routes' AND backend_type = 'walsender'})
	  or die "sender did not switch publications: $condition";
}

my $cutoff = publication_cutoff($pub, $sub, 'sub_routes',
	"SELECT ddlsync.refresh_table('orders')");
$sub->safe_psql('postgres', "$change ADD PUBLICATION p_reports WITH (ddlsync_cutoff = '$cutoff')");
wait_for_publications("query LIKE '%p_reports%' AND query LIKE '%p_overlap%'");
my $pubs = "SELECT subpublications FROM pg_subscription WHERE subname='sub_routes'";
my $before = $sub->safe_psql('postgres', $pubs);
like($before, qr/p_reports/, 'ROUTE-20.expand@add add a publication after a standalone refresh');

# The sender is streaming, but apply is blocked before the change carried
# only by p_overlap. A refresh would see reports in p_reports already.
my $lock = $sub->background_psql('postgres');
$lock->query_safe('BEGIN; SELECT * FROM reports WHERE id=1 FOR UPDATE');
$pub->safe_psql('postgres', "UPDATE reports SET memo='before' WHERE id=1");
$sub->poll_query_until('postgres', q{
SELECT EXISTS (SELECT FROM pg_stat_subscription JOIN pg_stat_activity USING (pid)
 WHERE subname='sub_routes' AND wait_event_type='Lock')})
  or die 'apply did not reach the locked row';
$cutoff = $pub->safe_psql('postgres', q{
BEGIN;
SET LOCAL pg_ddlsync.require_ready_ddl = on;
ALTER TABLE reports ALTER memo SET DEFAULT 'queued';
INSERT INTO reports (id) VALUES (0);
COMMIT;
SELECT pg_current_wal_insert_lsn();
INSERT INTO orders VALUES (0);
ALTER PUBLICATION p_reports ADD TABLE reports});
my $option = "ddlsync_cutoff = '$cutoff'";
my $drop = "$change DROP PUBLICATION p_overlap";
my $set = "$change SET PUBLICATION p_ddl, p_biz, p_reports";
sub rejected
{
	my ($sql, $error, $label) = @_;
	my ($rc, undef, $err) = $sub->psql('postgres', "\\set VERBOSITY verbose\n$sql");
	ok($rc && $err =~ $error, $label) or diag($err);
	BAIL_OUT("premature switch: $sql") unless $rc;
}
for my $case (['drop', $drop], ['set', $set])
{
	my ($key, $sql) = @$case;
	rejected($sql, qr/55000:.*changing publications requires ddlsync_cutoff/,
		"ROUTE-20.$key\@missing");
	rejected("$sql WITH ($option)", qr/55000:.*subscription has not reached ddlsync_cutoff/,
		"ROUTE-20.$key\@behind");
}
rejected("$drop WITH ($option, $option)", qr/42601:.*conflicting or redundant options/,
	'ROUTE-20.options@duplicate');
rejected("$drop WITH (ddlsync_cutoff = '0/0')", qr/22023:.*ddlsync_cutoff must be a valid nonzero LSN/,
	'ROUTE-20.options@zero');
is($sub->safe_psql('postgres', $pubs), $before, 'ROUTE-20.drain@preserved old route survives rejection');
$lock->query_safe('ROLLBACK');
$lock->quit;
$sub->poll_query_until('postgres', 'SELECT EXISTS (SELECT FROM orders WHERE id=0)')
  or die 'marker after cutoff did not arrive';
is($sub->safe_psql('postgres', 'TABLE reports ORDER BY id'), "0|queued\n1|before",
	'ROUTE-20.drain@rows the old route delivers both changes before the switch');
$sub->safe_psql('postgres', "$drop WITH ($option)");
wait_for_publications("query LIKE '%p_reports%' AND query NOT LIKE '%p_overlap%'");
is($sub->safe_psql('postgres', q{
SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid='reports'::regclass}),
	"'queued'::text", 'ROUTE-20.drain@default the queued default survives the switch');
is($sub->safe_psql('postgres', $managed), "orders\nreports",
	'ROUTE-05.subscriber-removal@registry dropping an overlapping publication preserves both registrations');

for my $case (
	['detach-ddl', 'DROP PUBLICATION p_ddl'],
	['drop-last-business', 'DROP PUBLICATION p_reports'],
	['set-without-last-business', 'SET PUBLICATION p_ddl, p_biz'])
{
	for my $refresh ('', ' WITH (refresh = false)')
	{
		my ($name, $action) = @$case;
		my $mode = !$refresh ? '' : $name eq 'detach-ddl' ? '-no-refresh'
		  : $action =~ /^SET/ ? '-set' : '-drop';
		$name = 'remove-without-refresh' if $refresh && $name ne 'detach-ddl';
		$action .= " WITH ($option)" unless $refresh || $name eq 'detach-ddl';
		my ($ret, $stdout, $stderr) =
		  $sub->psql('postgres', "$change $action$refresh");
		isnt($ret, 0, "ROUTE-06.$name\@rejected$mode reject $action$refresh")
		  or BAIL_OUT('the last route was removed');
		my $diagnostic = $name eq 'detach-ddl' ? qr/cannot detach p_ddl/
		  : $refresh ? qr/refresh/i : qr/reports.*registered|registered.*reports/i;
		like($stderr, $diagnostic, "ROUTE-06.$name\@diagnostic$mode diagnostic identifies the verification problem");
		is($sub->safe_psql('postgres', $state), 'r',
			"ROUTE-06.$name\@ready$mode the rejected change preserves the READY mapping");
	}
}

$pub->safe_psql('postgres', q{
CREATE INDEX memo_idx ON reports(memo);
INSERT INTO reports VALUES (2, 'after');
SELECT ddlsync.register_table('archive');
SELECT ddlsync.unregister_table('archive');
SELECT ddlsync.unregister_table('reports');
UPDATE orders SET id=1 WHERE id=0;
});
$pub->wait_for_catchup('sub_routes');
is($sub->safe_psql('postgres', $managed), 'orders',
	'ROUTE-07.direct@registry unregistration reaches the subscriber through the retained route');
is($sub->safe_psql('postgres', 'SELECT id FROM orders'), '1',
	'unrelated table continues to replicate');

is($sub->safe_psql('postgres', q{SELECT to_regclass('memo_idx'), * FROM reports ORDER BY id}),
	"memo_idx|0|queued\nmemo_idx|1|before\nmemo_idx|2|after",
	'ROUTE-05.subscriber-removal@rows both old and new rows and the new index survive route edits');

$cutoff = $pub->safe_psql('postgres', q{
COMMENT ON TABLE reports IS 'local';
SELECT pg_current_wal_insert_lsn();
INSERT INTO reports VALUES (3, 'native');
});
$pub->wait_for_catchup('sub_routes');
is($sub->safe_psql('postgres', q{
SELECT obj_description('reports'::regclass, 'pg_class'), memo FROM reports WHERE id = 3}),
	'|native', 'ROUTE-07.direct@rows only data follows an unregistered table');

$sub->safe_psql('postgres', "$change SET PUBLICATION p_ddl, p_biz WITH (ddlsync_cutoff = '$cutoff')");
wait_for_publications("query NOT LIKE '%p_reports%'");
is($sub->safe_psql('postgres', $state), '',
	'ROUTE-07.direct@detached a table can be detached after unregistration');

my $baseline = q{
SELECT table_name, column_name, data_type FROM information_schema.columns
WHERE table_schema = 'public' AND table_name IN ('reports', 'archive')
ORDER BY table_name, ordinal_position;
SELECT * FROM reports ORDER BY id;
SELECT * FROM archive ORDER BY id};
is($sub->safe_psql('postgres', $baseline), $pub->safe_psql('postgres', $baseline),
	'ROUTE-08.previously-populated@baseline verify matching columns and rows before skipping the initial copy');
$cutoff = publication_cutoff($pub, $sub, 'sub_routes',
	"SELECT ddlsync.refresh_table('orders')");
$sub->safe_psql('postgres', "$set WITH (copy_data = false, ddlsync_cutoff = '$cutoff')");
wait_for_publications("query LIKE '%p_reports%'");
like($sub->safe_psql('postgres', $pubs), qr/p_reports/,
	'ROUTE-20.expand@set SET expands a drained route without copying rows twice');
$pub->safe_psql('postgres', q{
SELECT ddlsync.register_table('reports');
SELECT ddlsync.register_table('archive');
ALTER TABLE reports ADD COLUMN reopened int DEFAULT 10;
ALTER TABLE archive ADD COLUMN memo text;
INSERT INTO reports VALUES (4, 'again', 50);
INSERT INTO archive VALUES (1, 'first');
});
$pub->wait_for_catchup('sub_routes');
is($sub->safe_psql('postgres', 'SELECT * FROM reports ORDER BY id'),
	"0|queued|10\n1|before|10\n2|after|10\n3|native|10\n4|again|50",
	'ROUTE-08.previously-populated@rows no duplicate copy and migration applies to old and new rows');
is($sub->safe_psql('postgres', 'SELECT * FROM archive'), '1|first',
	'ROUTE-08.previously-empty@rows subsequent DDL and the first insert both arrive');
is($sub->safe_psql('postgres', q{
SELECT srsubstate FROM pg_subscription_rel JOIN ddlsync.managed_tables ON relid = srrelid
WHERE srrelid = 'archive'::regclass}), 'r',
	'ROUTE-08.previously-empty@registry the reattached archive has one READY registration');

$sub->stop;
$pub->stop;
done_testing();
