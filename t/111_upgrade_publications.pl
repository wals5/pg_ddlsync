# Copyright (c) 2026, PostgreSQL Global Development Group

# Start with actual 2.0.0 catalogs. A binary replacement does not run
# CREATE EXTENSION again in databases already using SQL version 1.0.
use strict;
use warnings FATAL => 'all';
use Config;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $old = $ENV{PG_DDLSYNC_V2_INSTALL};
plan skip_all => 'set PG_DDLSYNC_V2_INSTALL to a 2.0.0 installation' unless $old;
die "missing pg_ctl in $old" unless -x "$old/bin/pg_ctl$Config{_exe}";
my $node = PostgreSQL::Test::Cluster->new('upgrade');
my $options = q{SELECT pubviaroot, pubgencols FROM pg_publication WHERE pubname='p_ddl'};
my $members = q{SELECT pubname, schemaname, tablename FROM pg_publication_tables
    WHERE schemaname = 'ddlsync' ORDER BY 1, 3};
my $preview = q{\i tools/upgrade_publications.sql};
my $apply = "\\set apply on\n$preview";
my %cases = (
	root => ['publish_via_partition_root=true', 't|n'],
	generated => ["publish_generated_columns='stored'", 'f|s'],
	combined => ["publish_via_partition_root=true, publish_generated_columns='stored'", 't|s']);

sub query { return $node->safe_psql(@_); }

my $bindir = q{SELECT setting FROM pg_config WHERE name='BINDIR'};
my $before;
{
	local $ENV{PATH} = "$old/bin$Config{path_sep}$ENV{PATH}";
	$node->init(allows_streaming => 'logical');
	$node->append_conf('postgresql.conf', "shared_preload_libraries = 'pg_ddlsync'");
	$node->start;
	$before = query('postgres', $bindir);
	for my $db (sort keys %cases)
	{
		query('postgres', "CREATE DATABASE $db");
		query($db, "CREATE PUBLICATION p_ddl WITH ($cases{$db}[0])");
		query($db, q{
CREATE EXTENSION pg_ddlsync;
CREATE PUBLICATION p_biz FOR ALL TABLES;
CREATE TABLE orders(id int PRIMARY KEY);
SET pg_ddlsync.require_ready_slot = off;
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1)});
	}
	query('postgres', q{
CREATE SCHEMA ddlsync;
CREATE TABLE public.items(id int PRIMARY KEY);
CREATE PUBLICATION "Old Bus" FOR TABLE public.items, TABLES IN SCHEMA ddlsync
    WITH (publish='insert');
CREATE PUBLICATION bus FOR TABLES IN SCHEMA ddlsync;
CREATE PUBLICATION p_ddl WITH (publish_via_partition_root=true);
CREATE EXTENSION pg_ddlsync});
	$node->stop;
}
$node->start;
isnt(query('postgres', $bindir), $before, 'restart the 2.0.0 cluster with the new binary');

# Use the complete, unfiltered dump and restore commands from the guide.
my ($example) = slurp_file('docs/operations.md')
  =~ /^```sh\n([^\n]*\bpg_dump -Fc [^\n]+\n.+?)^```/ms
  or die 'missing publisher restore example';
my $dir = PostgreSQL::Test::Utils::tempdir();

sub restore
{
	my ($db) = @_;
	my $target = "restored_$db";
	query('postgres', "CREATE DATABASE $target");
	local $ENV{PUBLISHER} = $node->connstr($db);
	local $ENV{RESTORED} = $node->connstr($target);
	$node->command_ok(['sh', '-ec', qq{cd "\$1"\n$example}, 'restore', $dir],
		"$db full publisher restore");
	return $target;
}

my $channel = 'p_ddl|ddlsync|ddl_channel';
for my $db (sort keys %cases)
{
	like(query($db, $preview), qr/p_ddl/, "$db preview identifies the publication");
	is(query($db, $options), $cases{$db}[1], "$db preview leaves legacy options intact");
	query($db, $apply);
	is(query($db, $options), 'f|n', "$db matches a fresh channel");
	is(query($db, $preview), '', "$db no remaining work");
	query($db, $apply);
	my $target = restore($db);
	is(query($target, $members), $channel, "$db only the channel is published");
	is(query($target, 'SELECT relid FROM ddlsync.managed_tables'), 'orders',
		"$db registration survived");
	is(query($target, q{
ALTER TABLE orders ADD COLUMN qty int DEFAULT 5;
INSERT INTO orders VALUES (2, 8);
TABLE orders ORDER BY id;
SELECT count(*) FROM ddlsync.ddl_channel WHERE op_type='ddl' AND table_name='orders'}),
		"1|5\n2|8\n1", "$db old row, new write and next migration agree");
}

my $db = 'postgres';
my $initial = query($db, $members);
like($initial, qr/Old Bus\|ddlsync\|managed_tables/, 'legacy schema membership survived restart');
like(query($db, $preview), qr/Old Bus/, 'preview identifies the quoted publication');
query($db, 'CREATE TABLE ddlsync.extra(id int PRIMARY KEY)');
my ($rc, undef, $err) = $node->psql($db, $apply);
ok($rc && $err =~ /extra/, 'stop before removing a business table from publication');
is(query($db, $options), 't|n', 'failed migration keeps the original options');
query($db, 'DROP TABLE ddlsync.extra');
is(query($db, $members), $initial, 'failed migration keeps both schema memberships');
query($db, $apply);
is(query($db, $preview), '', 'both schema conflicts and the option are resolved');
query($db, $apply);
my $restored = restore($db);
for my $name ($db, $restored)
{
	is(query($name, $members), $channel, "$name excludes both internal tables from business streams");
	is(query($name, q{
SELECT p.pubname, p.pubinsert, p.pubupdate, t.tablename
FROM pg_publication p LEFT JOIN pg_publication_tables t USING (pubname)
WHERE p.pubname IN ('Old Bus','bus') ORDER BY p.pubname COLLATE "C"}),
		"Old Bus|t|f|items\nbus|t|t|", "$name preserves publications, options and business members");
}
# A matching publication name alone never authorizes an option change.
query($db, 'CREATE DATABASE unrelated');
query('unrelated', 'CREATE PUBLICATION p_ddl WITH (publish_via_partition_root=true)');
($rc, undef, $err) = $node->psql('unrelated', $apply);
ok($rc && $err =~ /not installed/, 'reject a database without pg_ddlsync');
is(query('unrelated', $options), 't|n', 'unrelated publication is unchanged');

# Simulate an unexpected extra channel member on an isolated restored copy.
query($restored, q{
BEGIN;
SET LOCAL pg_ddlsync.enabled = off;
ALTER PUBLICATION p_ddl ADD TABLE public.items;
ALTER PUBLICATION p_ddl SET (publish_via_partition_root=true);
COMMIT});
($rc, undef, $err) = $node->psql($restored, $apply);
ok($rc && $err =~ /unexpected p_ddl/, 'reject a nonstandard channel');
is(query($restored, $options), 't|n', 'leave a nonstandard channel untouched');
$node->stop;
done_testing();
