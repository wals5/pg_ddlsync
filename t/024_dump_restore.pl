# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Utils;
use t::DDLSync qw(node subscribe);
use Test::More;

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sync');
$sub->safe_psql('postgres', 'CREATE TABLE public."Line Items"(id int PRIMARY KEY)');
$pub->safe_psql('postgres', q{
CREATE TABLE orders (id int PRIMARY KEY, qty int, tags text[] DEFAULT '{NULL,"NULL"}');
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1, 8, ARRAY['NULL',NULL]);
CREATE SCHEMA "Order Details";
CREATE TABLE "Order Details"."Line Items"(id int PRIMARY KEY, qty int);
CREATE TABLE public."Line Items"(id int PRIMARY KEY);
SELECT ddlsync.register_table('"Order Details"."Line Items"');
CREATE INDEX by_qty ON "Order Details"."Line Items" (qty);
INSERT INTO "Order Details"."Line Items" VALUES (1, 9)});
$pub->wait_for_catchup('sync');

# Run the restore half of the guide's shell example with the same full
# archive on isolated databases. Each guard alone would reject post-data DDL.
sub check_guarded_restore
{
	my ($db, $cmd, $source) = @_;
	for my $case (
		['ready', 'require_ready_ddl = on', qr/no ready logical replication slot/],
		['named', "required_ddl_slots = 'sync'", qr/slot "sync" has no matching stream/])
	{
		my ($name, $setting, $error) = @$case;
		my $id = "REC-04.$name";
		$db->safe_psql('postgres', "CREATE DATABASE $name");
		$db->safe_psql('postgres', "ALTER DATABASE $name SET pg_ddlsync.$setting");
		local $ENV{RESTORED} = $db->connstr($name);
		$db->command_ok($cmd, "$id\@restore restore without slots");
		is($db->safe_psql($name, q{
SELECT o.id, o.qty, pg_get_constraintdef(c.oid)
FROM ddlsync.managed_tables m
JOIN pg_constraint c ON c.conrelid = m.relid AND c.contype = 'p'
CROSS JOIN public.orders o
WHERE m.relid = 'public.orders'::regclass}), '1|8|PRIMARY KEY (id)',
			"$id\@snapshot restore the row, registration and primary key together");
		my ($rc, undef, $err) = $db->psql($name, 'ALTER TABLE orders ADD COLUMN note text');
		isnt($rc, 0, "$id\@rejected a new session still requires a route");
		like($err, $error, "$id\@diagnostic the original guard is active");
	}

	# Restore the same archive with the legacy array input setting. The
	# original restore in postgres provides the default-setting control.
	$db->safe_psql('postgres', 'CREATE DATABASE legacy_arrays');
	$db->safe_psql('postgres', 'ALTER DATABASE legacy_arrays SET array_nulls = off');
	{
		local $ENV{RESTORED} = $db->connstr('legacy_arrays');
		$db->command_ok($cmd, 'restore with array_nulls off on the destination');
	}
	my $default = q{
SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid='orders'::regclass};
	my $expected = $source->safe_psql('postgres', $default);
	for my $case (['postgres', 'on'], ['legacy_arrays', 'off'])
	{
		my ($name, $setting) = @$case;
		my $id = "REC-04.array-$setting";
		is($db->safe_psql($name, 'SHOW array_nulls'), $setting, "$id\@setting a new session keeps the database setting");
		is($db->safe_psql($name, 'SELECT tags FROM orders WHERE id=1'), q|{"NULL",NULL}|,
			"$id\@history the old row retains text NULL followed by SQL NULL");
		is($db->safe_psql($name, $default), $expected,
			"$id\@default the restored default matches the publisher");
		is($db->safe_psql($name, q{
BEGIN;
INSERT INTO orders(id) VALUES (2) RETURNING tags;
ROLLBACK}), q|{NULL,"NULL"}|,
			"$id\@insert a new row gets SQL NULL followed by text NULL");
	}

	# A conflicting publication fails after table data and constraints.
	$db->safe_psql('postgres', 'CREATE DATABASE conflict');
	$db->safe_psql('conflict', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
	local $ENV{RESTORED} = $db->connstr('conflict');
	$db->command_fails_like($cmd, qr/publication "p_biz" already exists/,
		'fail late in restore');
	is($db->safe_psql('conflict', q{
SELECT to_regclass('public.orders') IS NULL AND to_regnamespace('ddlsync') IS NULL
   AND to_regclass('public."Line Items"') IS NULL AND to_regnamespace('"Order Details"') IS NULL
   AND NOT EXISTS (SELECT FROM pg_extension WHERE extname = 'pg_ddlsync')
   AND EXISTS (SELECT FROM pg_publication WHERE pubname = 'p_biz')
   AND NOT EXISTS (SELECT FROM pg_publication WHERE pubname = 'p_ddl')}),
		't', 'REC-04.conflict@rollback leave no partial restore');
}

# An empty publication can predate installation. Its options are also
# included in pg_dump's redundant CREATE PUBLICATION on restore.
sub check_reused_publication
{
	my ($db, $cmd) = @_;
	$db->safe_psql('postgres', 'CREATE DATABASE reused');
	$db->safe_psql('postgres', 'CREATE DATABASE recovered');
	$db->safe_psql('reused', q{
CREATE PUBLICATION p_ddl WITH (publish_via_partition_root=true, publish_generated_columns='stored');
CREATE EXTENSION pg_ddlsync;
CREATE PUBLICATION p_biz FOR ALL TABLES;
CREATE TABLE orders(id int PRIMARY KEY);
SET pg_ddlsync.require_ready_slot=off;
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1)});
	is($db->safe_psql('reused', q{
SELECT pubviaroot, pubgencols FROM pg_publication WHERE pubname='p_ddl'}),
		'f|n', 'REC-23.reused@options');
	local $ENV{PUBLISHER} = $db->connstr('reused');
	local $ENV{RESTORED} = $db->connstr('recovered');
	ok(run_log($cmd), 'REC-23.reused@restore') or return;
	is($db->safe_psql('recovered', 'SELECT relid FROM ddlsync.managed_tables'),
		'orders', 'REC-23.reused@registry');
	is($db->safe_psql('recovered', q{
SELECT pubname, tablename, pubinsert, pubupdate, pubdelete, pubtruncate
FROM pg_publication_tables JOIN pg_publication USING (pubname)
WHERE schemaname='ddlsync' OR pubname='p_ddl'}),
		'p_ddl|ddl_channel|t|f|f|f', 'REC-23.reused@channel');
	is($db->safe_psql('recovered', q{
ALTER TABLE orders ADD COLUMN qty int DEFAULT 5;
INSERT INTO orders VALUES (2, 8);
TABLE orders ORDER BY id;
SELECT count(*) FROM ddlsync.ddl_channel WHERE op_type='ddl' AND table_name='orders'}),
		"1|5\n2|8\n1", 'REC-23.reused@migration');
}

sub check_money_restore
{
	my ($db, $cmd) = @_;
	# es_AR and C both use $, so a misplaced decimal comma can silently
	# multiply an amount by 100. de_DE exposes a mismatch as an input error.
	my ($comma) = grep { !$db->psql('postgres', "SET lc_monetary = '$_'") }
	  ('es_AR.UTF-8', 'de_DE.UTF-8');
	plan skip_all => 'requires a decimal-comma monetary locale' unless $comma;
	$db->safe_psql('postgres', "CREATE DATABASE prices TEMPLATE template0 ENCODING 'UTF8' LOCALE 'C'");
	$db->safe_psql('prices', q{
CREATE EXTENSION pg_ddlsync;
CREATE PUBLICATION p_biz FOR ALL TABLES;
SET pg_ddlsync.require_ready_slot = off;
SET lc_monetary = 'C';
CREATE TABLE fees (id int PRIMARY KEY, amount money DEFAULT '$12.34');
SELECT ddlsync.register_table('fees');
INSERT INTO fees VALUES (1, (-45.67)::money)});
	my $default = q{SET lc_monetary = 'C';
SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid='fees'::regclass};
	my $expected = $db->safe_psql('prices', $default);
	local $ENV{PUBLISHER} = $db->connstr('prices');
	for my $case (['dump', $comma, 'C'], ['restore', 'C', $comma], ['matched', $comma, $comma])
	{
		my ($key, $from, $to) = @$case;
		my $id = "REC-21.$key";
		my $name = "money_$key";
		$db->safe_psql('postgres', "ALTER DATABASE prices SET lc_monetary = '$from'");
		$db->safe_psql('postgres', "CREATE DATABASE $name TEMPLATE template0 ENCODING 'UTF8' LOCALE 'C'");
		$db->safe_psql('postgres', "ALTER DATABASE $name SET lc_monetary = '$to'");
		local $ENV{RESTORED} = $db->connstr($name);
		my $restored = run_log($cmd);
		is_deeply([map { $db->safe_psql($_, 'SHOW lc_monetary') } ('prices', $name)],
			[$from, $to], "$id\@settings fresh sessions keep both monetary formats");
		is($restored ? $db->safe_psql($name, 'SELECT amount::numeric FROM fees WHERE id=1')
			: 'restore failed', '-45.67', "$id\@history restore the original negative amount");
		next unless $restored;
		is($db->safe_psql($name, $default), $expected, "$id\@default the monetary literal survives");
		is($db->safe_psql($name, 'INSERT INTO fees(id) VALUES (2) RETURNING amount::numeric'),
			'12.34', "$id\@insert the default charges the original amount");
	}
}

sub restore_publisher
{
	my ($source, $name, @options) = @_;
	my $dir = PostgreSQL::Test::Utils::tempdir();
	my $db = PostgreSQL::Test::Cluster->new($name);
	$db->init(allows_streaming => 'logical');
	$db->append_conf('postgresql.conf', "shared_preload_libraries = 'pg_ddlsync'");
	$db->start;
	# Advance the OID counter independently before restoring.
	$db->safe_psql('postgres', q{
CREATE TABLE unrelated(id int PRIMARY KEY, info text);
DROP TABLE unrelated});

	# Exercise both commands from the guide. Reuse just the restore command
	# for an existing archive and for the simulated legacy dump.
	my ($example, $restore) = slurp_file('docs/operations.md')
	  =~ /^```sh\n([^\n]*\bpg_dump -Fc [^\n]+\n(.+?))^```/ms
	  or die 'missing publisher restore example';
	my $shell = sub { return ['sh', '-ec', qq{cd "\$1"\n$_[0]}, 'restore', $dir] };
	local $ENV{PUBLISHER} = $source->connstr('postgres');
	local $ENV{RESTORED} = $db->connstr('postgres');
	if (@options)
	{
		$source->command_ok(['pg_dump', '-Fc', '-f', "$dir/publisher.dump", @options, 'postgres'],
			"dump the publisher for $name");
		$example = $restore;
	}
	$db->command_ok($shell->($example), "restore $name without filtering publications");
	unless (@options)
	{
		check_guarded_restore($db, $shell->($restore), $source);
		check_reused_publication($db, $shell->($example));
		subtest 'REC-21 publisher money restore' => sub { check_money_restore($db, $shell->($example)) };
	}
	return $db;
}

my $restored = restore_publisher($pub, 'restored');
my @inventory = ('orders', '"Order Details"."Line Items"');
for my $table (@inventory)
{
	my $case = $table eq 'orders' ? 'REC-04.ordinary-names' : 'REC-04.same-name-different-schemas';
	my $id = "SELECT '$table'::regclass::oid";
	isnt($restored->safe_psql('postgres', $id), $pub->safe_psql('postgres', $id),
		"$case\@oid $table has a different OID after restore");
}
my $registry = q{SELECT relid, registered_at FROM ddlsync.managed_tables ORDER BY relid::text};
is($restored->safe_psql('postgres', $registry), $pub->safe_psql('postgres', $registry),
	'REC-04.same-name-different-schemas@inventory registration refers to the right schema and preserves the original timestamps');
is($restored->safe_psql('postgres', 'SELECT count(*) FROM ddlsync.ddl_channel'), '0',
	'REC-04.ordinary-names@history no historical events are restored or recaptured');
is($restored->safe_psql('postgres', q{
SELECT pubname, tablename, pubinsert, pubupdate, pubdelete, pubtruncate
FROM pg_publication_tables JOIN pg_publication USING (pubname)
WHERE schemaname = 'ddlsync' OR pubname = 'p_ddl'}),
	'p_ddl|ddl_channel|t|f|f|f', 'REC-04.ordinary-names@channel only the insert-only channel is published, exactly once');
my $rows = q{SELECT 'orders', * FROM orders ORDER BY id;
SELECT 'items', * FROM "Order Details"."Line Items" ORDER BY id;
SELECT 'other', * FROM public."Line Items" ORDER BY id};
is($restored->safe_psql('postgres', $rows), "orders|1|8|{\"NULL\",NULL}\nitems|1|9",
	'REC-04.ordinary-names@restored business data was restored');
is($restored->safe_psql('postgres', $rows), $sub->safe_psql('postgres', $rows),
	'REC-04.ordinary-names@baseline restored rows match the quiescent target');

# Declarations that would change the channel must still fail.
for my $sql (
	"CREATE PUBLICATION p_ddl WITH (publish = 'insert, update')",
	"ALTER PUBLICATION p_ddl ADD TABLE ONLY ddlsync.ddl_channel (event_id)",
	"ALTER PUBLICATION p_ddl ADD TABLE ONLY ddlsync.ddl_channel WHERE (true)",
	"ALTER PUBLICATION p_ddl ADD TABLE ONLY ddlsync.managed_tables",
	"ALTER PUBLICATION p_ddl DROP TABLE ONLY ddlsync.ddl_channel")
{
	my ($rc, $out, $err) = $restored->psql('postgres', $sql);
	isnt($rc, 0, "reject $sql");
}

# The source has remained quiescent since the backup. Both peers have the
# same data, so reconnect with a new slot and no second initial copy.
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION sync');
subscribe($restored, $sub, 'resumed', undef, 'WITH (copy_data=false)');
$restored->safe_psql('postgres', q{
CREATE INDEX orders_qty ON orders (qty);
INSERT INTO orders VALUES (2, 41);
CREATE INDEX after_restore ON "Order Details"."Line Items" (id, qty);
INSERT INTO "Order Details"."Line Items" VALUES (2, 42)});
$restored->wait_for_catchup('resumed');
is($sub->safe_psql('postgres', q{SELECT to_regclass('"Order Details".after_restore') IS NOT NULL}),
	't', 'REC-04.same-name-different-schemas@index the index reaches the intended schema');
is($sub->safe_psql('postgres', q{SELECT * FROM "Order Details"."Line Items" ORDER BY id}),
	"1|9\n2|42", 'REC-04.same-name-different-schemas@rows new rows arrive without duplicating old data');
is($sub->safe_psql('postgres', q{
SELECT to_regclass('orders_qty') IS NOT NULL;
SELECT * FROM orders ORDER BY id}), "t\n1|8|{\"NULL\",NULL}\n2|41|{NULL,\"NULL\"}",
	'REC-04.ordinary-names@rows the new index and row follow the restored registration');

# Simulate an older dump with business data but no registration rows.
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION resumed');
my $legacy = restore_publisher($restored, 'legacy',
	'--exclude-table-data=ddlsync.managed_tables');
is($legacy->safe_psql('postgres', $registry), '',
	'REC-05.base@missing a legacy archive cannot supply the missing registrations');
is($legacy->safe_psql('postgres', $rows), $sub->safe_psql('postgres', $rows),
	'REC-05.base@baseline match all target data before reconnecting without an initial copy');
subscribe($legacy, $sub, 'recovered', undef, 'WITH (copy_data = false)');
for my $table (@inventory)
{
	$legacy->safe_psql('postgres', "SELECT ddlsync.register_table('$table')");
}
my $listed = q{SELECT relid FROM ddlsync.managed_tables ORDER BY relid::text COLLATE "C"};
is($legacy->safe_psql('postgres', $listed), join("\n", sort @inventory),
	'REC-05.base@inventory rebuild exactly the independent inventory, leaving the namesake unmanaged');
$legacy->safe_psql('postgres', q{
ALTER TABLE orders ADD COLUMN note text;
INSERT INTO orders(id,qty,note) VALUES (3, 10, 'resumed');
CREATE INDEX recovered_qty ON "Order Details"."Line Items" (qty, id)});
$legacy->wait_for_catchup('recovered');
is($sub->safe_psql('postgres', q{
SELECT note FROM orders WHERE id = 3;
SELECT to_regclass('"Order Details".recovered_qty') IS NOT NULL}), "resumed\nt",
	'REC-05.base@rows re-enrolled tables receive fresh DDL and data');
done_testing();
