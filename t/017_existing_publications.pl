# Copyright (c) 2026, PostgreSQL Global Development Group

# Attach pg_ddlsync to a running FOR ALL TABLES subscription.
use strict;
use warnings FATAL => 'all';
use t::DDLSync qw(publication_cutoff node subscribe wait_channel);
use Test::More;

my $tables = q{
CREATE TABLE orders (id int PRIMARY KEY, amount int);
CREATE TABLE parent (v int);
CREATE TABLE child () INHERITS (parent);
CREATE TABLE region (id int) PARTITION BY LIST (id);
CREATE TABLE east PARTITION OF region FOR VALUES IN (1);
};
my $pub = PostgreSQL::Test::Cluster->new('pub');
$pub->init(allows_streaming => 'logical');
$pub->append_conf('postgresql.conf', "shared_preload_libraries = 'pg_ddlsync'");
$pub->start;

# A publication of the extension schema would pick up both internal tables
# as soon as the extension creates them, even if the schema starts empty.
$pub->safe_psql('postgres', 'CREATE DATABASE schema_conflict');
$pub->safe_psql('schema_conflict', q{
CREATE SCHEMA ddlsync;
CREATE PUBLICATION bus FOR TABLES IN SCHEMA ddlsync});
my ($failed, undef, $error) = $pub->psql('schema_conflict', 'CREATE EXTENSION pg_ddlsync');
isnt($failed, 0, 'START-07.schema@reject');
like($error, qr/\bbus\b/, 'START-07.schema@error');
is($pub->safe_psql('schema_conflict', q{
SELECT pubname FROM pg_publication JOIN pg_publication_namespace ON pnpubid=pg_publication.oid
WHERE pnnspid='ddlsync'::regnamespace}), 'bus', 'START-07.schema@preserved');
is($pub->safe_psql('schema_conflict', q{
SELECT NOT EXISTS (SELECT FROM pg_extension WHERE extname='pg_ddlsync')
   AND NOT EXISTS (SELECT FROM pg_publication WHERE pubname='p_ddl')
   AND to_regclass('ddlsync.ddl_channel') IS NULL
   AND to_regclass('ddlsync.managed_tables') IS NULL}), 't', 'START-07.schema@rollback');
if ($failed)
{
	is($pub->safe_psql('schema_conflict', q{
ALTER PUBLICATION bus DROP TABLES IN SCHEMA ddlsync;
CREATE EXTENSION pg_ddlsync;
CREATE PUBLICATION normal FOR ALL TABLES;
SELECT pubname, tablename FROM pg_publication_tables WHERE schemaname='ddlsync'}),
		'p_ddl|ddl_channel', 'START-07.schema@retry');
}

$pub->safe_psql('postgres', qq{
$tables
INSERT INTO orders VALUES (1, 42);
CREATE PUBLICATION p_biz FOR ALL TABLES;
});
my $sub = node('sub', $tables);
subscribe($pub, $sub, 'live', 'p_biz', 'WITH (streaming = off)');
is($sub->safe_psql('postgres', 'SELECT * FROM orders'), '1|42',
	'native subscription has copied the existing row');

$pub->safe_psql('postgres', q{
CREATE SEQUENCE seq;
CREATE PUBLICATION "All tables" FOR ALL TABLES EXCEPT (TABLE ONLY parent, region),
    ALL SEQUENCES WITH (publish = 'insert', publish_via_partition_root = true);
CREATE PUBLICATION explicit_orders FOR TABLE orders;
CREATE PUBLICATION schema_orders FOR TABLES IN SCHEMA public;
CREATE PUBLICATION p_ddl FOR ALL TABLES;
});
my $business = q{
SELECT pubname, puballtables, puballsequences, pubinsert, pubupdate, pubviaroot,
       array(SELECT prrelid::regclass::text FROM pg_publication_rel r
             WHERE r.prpubid = p.oid AND r.prexcept
               AND prrelid::regclass::text NOT LIKE 'ddlsync.%' ORDER BY 1)
FROM pg_publication p WHERE pubname <> 'p_ddl' ORDER BY pubname};
my $original = $pub->safe_psql('postgres', $business);
my ($rc, $out, $err) = $pub->psql('postgres', 'CREATE EXTENSION pg_ddlsync');
isnt($rc, 0, 'START-04.base@reject reserved publication name conflict aborts installation');
like($err, qr/p_ddl.*already has members/, 'START-04.base@error name conflict identifies the existing publication');
is($pub->safe_psql('postgres', q{
SELECT puballtables FROM pg_publication WHERE pubname = 'p_ddl'}), 't',
	'START-04.base@preserved the existing publication was not repurposed');
$pub->safe_psql('postgres', 'DROP PUBLICATION p_ddl');
$pub->safe_psql('postgres', 'BEGIN; CREATE EXTENSION pg_ddlsync; ROLLBACK');
is($pub->safe_psql('postgres', $business), $original, 'START-04.base@rollback install rollback preserves publications');
$pub->safe_psql('postgres', q{
CREATE EXTENSION pg_ddlsync;
DROP EXTENSION pg_ddlsync;
CREATE EXTENSION pg_ddlsync;
});
is($pub->safe_psql('postgres', $business), $original,
	'START-03.all-with-exclusions@options preserves exclusions, sequence membership and options');
is($pub->safe_psql('postgres', q{
SELECT pubname, tablename FROM pg_publication_tables WHERE schemaname = 'ddlsync'}),
	'p_ddl|ddl_channel', 'START-04.base@retry only p_ddl publishes the channel and no publication publishes the registry')
  or BAIL_OUT('business publications contain extension tables');
is($pub->safe_psql('postgres', q{
SELECT tablename FROM pg_publication_tables WHERE pubname = 'All tables' ORDER BY 1}),
	"child\norders", 'START-03.all-with-exclusions@members excluded parent does not exclude its inheritance child');
is($pub->safe_psql('postgres', q{
SELECT tablename FROM pg_publication_tables WHERE pubname = 'explicit_orders'}),
	'orders', 'START-03.explicit@members retains the selected table');
is($pub->safe_psql('postgres', q{
SELECT tablename FROM pg_publication_tables WHERE pubname = 'schema_orders' ORDER BY 1}),
	"child\neast\norders\nparent", 'START-03.schema@members retains the business schema');

# Identical current membership would not reveal a schema flattened into
# an explicit list during extension installation.
my ($explicit, $schema) = split /\n/, $pub->safe_psql('postgres', q{
BEGIN;
CREATE TABLE later (id int);
SELECT count(*) FROM pg_publication_tables WHERE pubname='explicit_orders' AND tablename='later';
SELECT count(*) FROM pg_publication_tables WHERE pubname='schema_orders' AND tablename='later';
ROLLBACK});
is($explicit, '0', 'START-03.explicit@later an unrelated new table stays out');
is($schema, '1', 'START-03.schema@later a new table joins the schema publication');

$sub->safe_psql('postgres', 'CREATE SEQUENCE seq');
my $cutoff = publication_cutoff($pub, $sub, 'live', 'UPDATE orders SET amount = 42 WHERE id = 1');
$sub->safe_psql('postgres', qq{
ALTER SUBSCRIPTION live ADD PUBLICATION p_ddl, explicit_orders, schema_orders, "All tables"
    WITH (ddlsync_cutoff = '$cutoff')});
wait_channel($pub, $sub, 'live');

$pub->safe_psql('postgres', q{
SELECT ddlsync.register_table('orders');
ALTER TABLE orders ADD COLUMN qty int DEFAULT 5;
INSERT INTO orders VALUES (2, 100, 8);
});
$pub->wait_for_catchup('live');
is($sub->safe_psql('postgres', 'SELECT * FROM orders ORDER BY id'),
	"1|42|5\n2|100|8", 'START-03.all-with-exclusions@rows existing subscription carries DDL and new rows');
$sub->stop;
$pub->stop;
done_testing();
