# Copyright (c) 2026, PostgreSQL Global Development Group

# Equal enum labels and object names do not guarantee equal physical values.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

# Allocate the partition parents before skewing the OIDs of the enum labels.
my $setup = q{
CREATE TYPE stage AS ENUM ();
CREATE TABLE routing(v stage) PARTITION BY HASH(v);
CREATE TABLE numbers(i int) PARTITION BY HASH(i);
CREATE TYPE item AS (v stage);
CREATE DOMAIN phase AS stage;
CREATE TYPE span AS RANGE (subtype=stage, multirange_type_name=spans)};
my $pub = node('pub', $setup);
my $sub = node('sub', $setup);
sub source { $pub->safe_psql('postgres', shift); }
sub target { $sub->safe_psql('postgres', shift); }
source(q{ALTER TYPE stage ADD VALUE 'draft'; ALTER TYPE stage ADD VALUE 'sent'});
target(q{ALTER TYPE stage ADD VALUE 'sent'; ALTER TYPE stage ADD VALUE 'draft' BEFORE 'sent'});
my $labels = q{SELECT enum_range(NULL::stage), min(oid) FILTER (WHERE enumlabel='draft')
 < min(oid) FILTER (WHERE enumlabel='sent') FROM pg_enum WHERE enumtypid='stage'::regtype};
is(source($labels), '{draft,sent}|t', 'REF-20.lt@pub logical and physical order agree');
is(target($labels), '{draft,sent}|f', 'REF-20.lt@sub only physical order differs');
my $draft = q{SELECT oid FROM pg_enum WHERE enumtypid='stage'::regtype AND enumlabel='draft'};
isnt(source($draft), target($draft), 'REF-19.enum-plain@oids same label, different OIDs');
my $parents = q{SELECT 'routing'::regclass::oid, 'numbers'::regclass::oid};
is(source($parents), target($parents), 'REF-21.enum@parents both parents have the same OIDs');
my ($route, $numbers) = split /\|/, source($parents);

source('CREATE TABLE catalog_items(id int)');
target('CREATE TABLE extra(id int PRIMARY KEY); CREATE TABLE catalog_items(id int)');
my $oid = q{SELECT 'catalog_items'::regclass::oid};
isnt(source($oid), target($oid), 'REF-22.regclass@oids same name, different OIDs');
source('CREATE PUBLICATION p_biz FOR ALL TABLES');
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');
my @aliases = qw(regproc regprocedure regoper regoperator regtype regnamespace
  regrole regdatabase regcollation regconfig regdictionary);
my $columns = join ', ', map { "r_$_ $_" } @aliases;
source(qq{
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments');
CREATE TABLE samples(id int PRIMARY KEY, v stage, ref regclass, $columns);
CREATE INDEX by_stage ON samples USING hash(v);
SELECT ddlsync.register_table('samples');
INSERT INTO samples(id,v,ref) VALUES (1,'draft','catalog_items');
INSERT INTO payments VALUES (1)});
check_payment($sub, 'sales', 1, 'REF-23.logical@setup');

sub reject
{
	my ($id, $type, $expr, $backfill) = @_;
	my $definition = $backfill ? "DEFAULT $expr" : "GENERATED ALWAYS AS ($expr) STORED";
	my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
	my $before = source($events);
	my $sql = "ALTER TABLE samples ADD bad $type $definition";
	my ($rc, undef, $err) = $pub->psql('postgres', "\\set VERBOSITY verbose\n$sql");
	ok($rc && $err =~ /0A000:.*node-local OID/, "$id\@error") or diag($err || "accepted $sql");
	is(source($events), $before, "$id\@events");
	is(source(q{SELECT count(*) FROM pg_attribute WHERE attrelid='samples'::regclass AND attname='bad'}),
		'0', "$id\@unchanged");
	# Keep later cases independent if this computation was accepted.
	source('ALTER TABLE samples DROP bad') unless $rc;
}

my %hash = (
	enum => 'v',
	array => 'ARRAY[v::phase]',
	record => 'ROW(v)::item',
	range => 'span(v,NULL)',
	multirange => 'spans(span(v,NULL))');
for my $kind (sort keys %hash)
{
	for my $variant (qw(plain extended))
	{
		my $id = "REF-19.$kind-$variant";
		my $fn = $kind eq 'enum' ? 'hashenum' : "hash_$kind";
		my $seeded = $variant eq 'extended';
		$fn .= $kind eq 'enum' ? 'extended' : '_extended' if $seeded;
		my $seed = $seeded ? ', 1' : '';
		my $expr = "$fn($hash{$kind}$seed)";
		my $probe = "SELECT $expr FROM samples";
		isnt(source($probe), target($probe), "$id\@local");
		reject($id, $seeded ? 'bigint' : 'int', $expr);
	}
}
reject('REF-19.default', 'bigint', q{hashenumextended('draft'::stage,1)}, 1);

for my $op (qw(lt le gt ge cmp nested))
{
	my $fn = $op eq 'cmp' ? 'btrecordimagecmp' : $op eq 'nested' ? 'record_image_lt' : "record_image_$op";
	my $cast = $op eq 'nested' ? '::item' : '';
	my $expr = "$fn(ROW(v)$cast,ROW('sent'::stage)$cast)";
	my $probe = "SELECT $expr FROM samples";
	isnt(source($probe), target($probe), "REF-20.$op\@local");
	reject("REF-20.$op", $op eq 'cmp' ? 'int' : 'bool', $expr);
}

# A modular collision is possible. Use a bucket that distinguishes the two nodes.
my ($modulus, $bucket);
for my $m (101, 103, 107)
{
	my $probe = "SELECT r FROM generate_series(0,$m-1) r WHERE satisfies_hash_partition($route,$m,r,'draft'::stage)";
	($modulus, $bucket) = ($m, source($probe));
	last if $bucket ne target($probe);
}
my $expr = "satisfies_hash_partition($route,$modulus,$bucket,v)";
is(source("SELECT $expr FROM samples") . target("SELECT $expr FROM samples"), 'tf', 'REF-21.enum@local');
reject('REF-21.enum', 'bool', $expr);
my $send = 'SELECT regclasssend(ref) FROM samples';
isnt(source($send), target($send), 'REF-22.regclass@local');
reject('REF-22.regclass', 'bytea', 'regclasssend(ref)');
reject('REF-22.default', 'bytea', q{regclasssend('catalog_items'::regclass)}, 1);
for my $type (@aliases)
{
	reject("REF-22.$type", 'bytea', "${type}send(r_$type)");
}

# The same schema accepts logical ordering, hash indexes and ordinary bytes.
my $first = source("SELECT r FROM generate_series(0,100) r WHERE satisfies_hash_partition($numbers,101,r,1)");
my $integer = "satisfies_hash_partition($numbers,101,$first,id)";
source(qq{
ALTER TABLE samples
  ADD earlier bool GENERATED ALWAYS AS (record_lt(ROW(v),ROW('sent'::stage))) STORED,
  ADD first_bucket bool GENERATED ALWAYS AS ($integer) STORED,
  ADD data bytea GENERATED ALWAYS AS (int4send(id)) STORED;
SELECT ddlsync.refresh_table('samples');
INSERT INTO samples(id,v,ref) VALUES (2,'sent','catalog_items');
INSERT INTO payments VALUES (2)});
check_payment($sub, 'sales', 2, 'REF-23.logical@applied');
for my $node ($pub, $sub)
{
	my $side = $node->name;
	is($node->safe_psql('postgres', q{SELECT id, v, earlier, ref, encode(data,'hex') FROM samples ORDER BY id}),
		"1|draft|t|catalog_items|00000001\n2|sent|f|catalog_items|00000002", "REF-23.logical\@rows-$side");
	is($node->safe_psql('postgres', "SELECT count(*) FROM samples WHERE first_bucket = $integer"),
		'2', "REF-21.integer\@rows-$side");
	is($node->safe_psql('postgres', q{SELECT count(*) FROM pg_attribute
 WHERE attrelid='samples'::regclass AND attname='bad'}), '0', "REF-23.logical\@absent-$side");
}
$sub->stop;
$pub->stop;
done_testing();
