# Copyright (c) 2026, PostgreSQL Global Development Group

# Reinterpreting an existing numeric key as regclass can lose later updates
# and deletes even while the subscription keeps applying other writes.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Utils qw(slurp_file);
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $types = q{
CREATE DOMAIN object_number AS oid;
CREATE DOMAIN object_ref AS regclass;
CREATE DOMAIN numbers AS oid[];
CREATE DOMAIN objects AS regclass[]};
my $pub = node('pub', "$types; CREATE PUBLICATION p_biz FOR ALL TABLES");
my $sub = node('sub', $types);
sub source { $pub->safe_psql('postgres', shift); }
sub target { $sub->safe_psql('postgres', shift); }
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');
source('CREATE TABLE alpha(i int)');
target('CREATE TABLE other(i int); CREATE TABLE alpha(i int)');
my $lookup = q{SELECT 'alpha'::regclass::oid};
my $oid = source($lookup);
isnt(target($lookup), $oid, 'REF-09.key@oids the same name has different local keys');

my $marker = 0;
sub migrate
{
	my ($sql) = @_;
	++$marker;
	source("$sql; INSERT INTO payments VALUES ($marker)");
	check_payment($sub, 'sales', $marker);
}

# The smallint column is deliberately NULL. The rule concerns table
# emptiness and must not depend on a scan of individual column values.
migrate(qq{
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments');
CREATE TABLE refs(id oid PRIMARY KEY, note text, s smallint, i int, b bigint,
    n object_number, ids oid[], nums numbers, refs regclass[], names object_ref[]);
SELECT ddlsync.register_table('refs');
INSERT INTO refs VALUES ($oid,'old',NULL,$oid,$oid,$oid,'{$oid,NULL}','{$oid,NULL}',
                         '{alpha,NULL}','{alpha,NULL}')});
my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';

sub rejected
{
	my ($id, $column, $sql, $read) = @_;
	my $before = source($read);
	my $count = source($events);
	my ($rc, undef, $error) = $pub->psql('postgres', "\\set VERBOSITY verbose\n$sql");
	ok($rc && $error =~ /0A000:.*"$column".*node-local OID/, "$id\@error") or diag($error);
	is(source($events), $count, "$id\@events");
	is(source($read), $before, "$id\@unchanged original state survives");
}

for my $case (
	['key', 'id', 'regclass'], ['int2', 's', 'regclass'], ['int4', 'i', 'regclass'],
	['int8', 'b', 'regclass'], ['domain', 'n', 'object_ref'],
	['array', 'ids', 'regclass[]'], ['array-domain', 'nums', 'objects'],
	['reverse', 'refs', 'oid[]'], ['reverse-domain', 'names', 'bigint[]'])
{
	my ($key, $column, $type) = @$case;
	rejected("REF-09.$key", $column, "ALTER TABLE refs ALTER $column TYPE $type",
		"SELECT pg_typeof($column), $column FROM refs");
}

# Verify the affected row after each marker. A missing key need not stop apply.
my $rows = 'SELECT pg_typeof(id), id, note FROM refs';
migrate("UPDATE refs SET note='edited'");
is(target($rows), "oid|$oid|edited", 'REF-09.key@update numeric key still locates the row');
migrate('DELETE FROM refs');
is(target($rows), '', 'REF-09.key@delete the same key removes it');

# The publisher is empty but one subscriber-only row still needs a backfill.
sub retry_empty
{
	my ($id, $table, $column, $change, $read, $expected) = @_;
	target("INSERT INTO $table(id,note) VALUES (42,'local')");
	my $start = -s $sub->logfile;
	++$marker;
	source("BEGIN; INSERT INTO payments VALUES ($marker); ALTER TABLE $table $change; COMMIT");
	my $paid = "SELECT count(*) FROM payments WHERE id=$marker";
	$sub->poll_query_until('postgres', qq{
SELECT NOT subenabled OR ($paid)>0 FROM pg_subscription WHERE subname='sales'})
	  or die "no outcome for $id";
	like(slurp_file($sub->logfile, $start), qr/"$column".*node-local OID/, "$id\@error");
	is(target($read), $expected, "$id\@unchanged keeps the local row and layout");
	is(target($paid), '0', "$id\@queued the earlier payment rolls back");
	target("DELETE FROM $table WHERE note='local'; ALTER SUBSCRIPTION sales ENABLE");
	check_payment($sub, 'sales', $marker, "$id\@retry");
}

retry_empty('REF-09.subscriber', 'refs', 'id', 'ALTER id TYPE regclass, ALTER ids TYPE regclass[]',
	$rows, 'oid|42|local');

migrate(q{INSERT INTO refs(id,note,ids) VALUES ('alpha','new','{alpha,NULL}')});
is(target($rows), 'regclass|alpha|new', 'REF-09.empty@insert new keys resolve by name');
migrate(q{UPDATE refs SET note='edited' WHERE id='alpha'::regclass});
is(target($rows), 'regclass|alpha|edited', 'REF-09.empty@update finds the local key');
migrate(q{DELETE FROM refs WHERE id='alpha'::regclass});
is(target($rows), '', 'REF-09.empty@delete removes the local key');

migrate(q{
INSERT INTO refs(id,note,ids) VALUES ('alpha','kept','{alpha,NULL}');
ALTER TABLE refs ALTER id TYPE object_ref, ALTER ids TYPE object_ref[]});
for my $n ($pub, $sub)
{
	is($n->safe_psql('postgres', 'SELECT pg_typeof(id),id,pg_typeof(ids),ids FROM refs'),
		'object_ref|alpha|object_ref[]|{alpha,NULL}',
		'REF-09.named@' . $n->name . ' domain conversions retain existing object names');
}

# Stored expressions run locally even for rows inserted after registration.
source(q{CREATE TABLE pending(v oid, ref regclass GENERATED ALWAYS AS (v) STORED)});
rejected('REF-10.register', 'ref', q{SELECT ddlsync.register_table('pending')},
	q{SELECT count(*) FROM ddlsync.managed_tables WHERE relid='pending'::regclass});
migrate(q{
CREATE TABLE links(id int PRIMARY KEY, note text, s smallint, i int, b bigint, ids oid[],
    ref regclass GENERATED ALWAYS AS ('alpha'::regclass) STORED);
SELECT ddlsync.register_table('links')});
my $schema = "\\set table public.links\n\\i tools/schema.sql";
rejected('REF-10.empty', 'short_ref',
	'ALTER TABLE links ADD short_ref regclass GENERATED ALWAYS AS (s) STORED', $schema);
retry_empty('REF-10.subscriber', 'links', 'fallback', "ADD fallback regclass DEFAULT $oid",
	q{SELECT id,note,to_jsonb(links) ? 'fallback' FROM links}, '42|local|f');
migrate(qq{INSERT INTO links(id,note,i,b,ids) VALUES(1,'old',$oid,$oid,'{$oid,NULL}')});
is(target('SELECT fallback FROM links'), 'alpha',
	'REF-10.subscriber@insert new row carries a reference by name');

for my $case (
	['default-array', 'items', "ADD items regclass[] DEFAULT ARRAY[$oid]::regclass[]"],
	['generated', 'wrapped', 'ADD wrapped object_ref GENERATED ALWAYS AS (i) STORED'],
	['generated-array', 'items_ref', 'ADD items_ref regclass[] GENERATED ALWAYS AS (ids) STORED'],
	['replace', 'ref', 'ALTER ref SET EXPRESSION AS (b::regclass)'],
	['identity', 'track', "ADD track regclass NOT NULL DEFAULT $oid,
	    ADD CONSTRAINT track_u UNIQUE(track), REPLICA IDENTITY USING INDEX track_u"])
{
	my ($key, $column, $action) = @$case;
	rejected("REF-10.$key", $column, "ALTER TABLE links $action", $schema);
}
migrate(q{UPDATE links SET note='edited' WHERE id=1});
is(target('SELECT id,note FROM links'), '1|edited', 'REF-10.identity@update still reaches the row');
migrate('DELETE FROM links WHERE id=1');
is(target('SELECT count(*) FROM links'), '0', 'REF-10.identity@delete leaves no stale key');

# Rebuild the same kind of replica identity using a name instead of a number.
migrate(q{
TRUNCATE links;
INSERT INTO links(id,note) VALUES (2,'new');
ALTER TABLE links ADD named regclass NOT NULL DEFAULT 'alpha'::regclass,
    ADD CONSTRAINT named_u UNIQUE(named), REPLICA IDENTITY USING INDEX named_u,
    ALTER ref SET EXPRESSION AS (named)});
is(target(q{SELECT indexrelid::regclass FROM pg_index WHERE indrelid='links'::regclass AND indisreplident}),
	'named_u', 'REF-10.named@identity subscriber uses the new reference key');
is(target('SELECT named,ref FROM links'), 'alpha|alpha', 'REF-10.named@backfill both references resolve locally');
migrate(q{UPDATE links SET note='changed' WHERE id=2});
is(target('SELECT id,note FROM links'), '2|changed', 'REF-10.named@update finds the new replica key');
migrate('DELETE FROM links WHERE id=2');
is(target('SELECT count(*) FROM links'), '0', 'REF-10.named@delete removes the new replica key');

$sub->stop;
$pub->stop;
done_testing();
