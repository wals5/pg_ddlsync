# Copyright (c) 2026, PostgreSQL Global Development Group

# A record comparison can order references without an explicit cast to oid.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $types = q{
CREATE TYPE wrapped AS (item regclass, n int);
CREATE DOMAIN wrapped_ref AS wrapped;
CREATE TYPE bundle AS (members wrapped[]);
CREATE TYPE amount AS (n int);
CREATE TYPE ref_span AS RANGE (subtype=regclass, multirange_type_name=ref_spans)};
my $pub = node('pub', "$types; CREATE PUBLICATION p_biz FOR ALL TABLES");
my $sub = node('sub', $types);
sub source { $pub->safe_psql('postgres', shift); }
sub target { $sub->safe_psql('postgres', shift); }
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');
source('CREATE TABLE alpha(i int); CREATE TABLE beta(i int)');
target('CREATE TABLE beta(i int); CREATE TABLE alpha(i int)');
my $functions = q{
CREATE FUNCTION rec(v regclass, OUT val regclass, OUT n int) RETURNS record
    LANGUAGE sql IMMUTABLE AS 'SELECT v, 1';
CREATE FUNCTION recint(v regclass, OUT val int, OUT n int) RETURNS record
    LANGUAGE sql IMMUTABLE AS $$SELECT CASE WHEN v='public.alpha'::regclass THEN 1 ELSE 2 END, 1$$;
CREATE FUNCTION wrap(v anyelement, z int DEFAULT 1, OUT val anyelement, OUT seq int) RETURNS record
    LANGUAGE sql IMMUTABLE AS 'SELECT v, z';
CREATE FUNCTION mystery(v regclass) RETURNS record
    LANGUAGE sql IMMUTABLE AS 'SELECT ROW(v,1)'};
source($functions);
target($functions);
my $order = q{SELECT 'alpha'::regclass::oid < 'beta'::regclass::oid};
is(source($order) . target($order), 'tf', 'REF-11.register@order references sort in opposite orders');

my $marker = 0;
sub migrate
{
	my ($sql, $label) = @_;
	++$marker;
	source("$sql; INSERT INTO payments VALUES ($marker)");
	check_payment($sub, 'sales', $marker, $label);
}

sub rejected
{
	my ($key, $sql, $state, $group) = @_;
	my $id = ($group // 'REF-11') . ".$key";
	my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
	my $count = source($events);
	my $before = source($state);
	my ($rc, undef, $err) = $pub->psql('postgres', "\\set VERBOSITY verbose\n$sql");
	my $reason = $key eq 'unknown'
		? 'cannot determine the fields of an anonymous record used for ordering'
		: 'node-local OID';
	ok($rc && $err =~ /0A000:.*$reason/, "$id\@error") or diag($err || "accepted $sql");
	is(source($events), $count, "$id\@events");
	is(source($state), $before, "$id\@unchanged");
}

source(q{CREATE TABLE candidate(x wrapped, y wrapped,
    earlier bool GENERATED ALWAYS AS (x < y) STORED)});
rejected('register', q{SELECT ddlsync.register_table('candidate')},
	q{SELECT count(*) FROM ddlsync.managed_tables WHERE relid='candidate'::regclass});
migrate(q{
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments');
CREATE TABLE items(id int PRIMARY KEY, a regclass, b regclass, x wrapped, y wrapped, tag int, span ref_span);
SELECT ddlsync.register_table('items');
INSERT INTO items VALUES (1,'alpha','beta','(alpha,8)','(beta,2)',0,ref_span('alpha',NULL))});

for my $spec (
	['anonymous', 'int', 'btrecordcmp(ROW(a), ROW(b))'],
	['image', 'bool', 'record_image_lt(ROW(a), ROW(b))'],
	['records', 'int', 'btarraycmp(ARRAY[ROW(a)], ARRAY[ROW(b)])'],
	['range', 'int', 'range_cmp(ref_span(a,NULL), ref_span(b,NULL))'],
	['multirange', 'int', 'multirange_cmp(ref_spans(ref_span(a,NULL)),ref_spans(ref_span(b,NULL)))'],
	['multi', 'bool', '(x,id) < (y,id)', 'REF-12'],
	['arrays', 'bool', '(ARRAY[a],id) < (ARRAY[b],id)', 'REF-12'],
	['tuples', 'bool', '(ROW(a),id) < (ROW(b),id)', 'REF-12'],
	['before', 'bool', 'ref_span(NULL,a) << ref_span(b,NULL)', 'REF-13'],
	['contains', 'bool', 'ref_span(a,NULL) @> b', 'REF-13'],
	['bounds', 'regclass', q{lower(ref_spans(ref_span(a,a,'[]'),ref_span(b,b,'[]')))}, 'REF-13'],
	['column', 'bool', 'span @> b', 'REF-13'],
	['nullif', 'ref_span', 'NULLIF(span,span)', 'REF-13'],
	['nulltest', 'bool', 'NULLIF(span,span) IS NULL', 'REF-13'],
	['anyrange', 'bool', 'b <@ ANY (ARRAY[span])', 'REF-13'],
	['condition', 'int', 'btrecordcmp(CASE WHEN record_lt(ROW(a),ROW(b)) THEN ROW(1) ELSE ROW(2) END,ROW(1))', 'REF-14'],
	['branch', 'int', 'btrecordcmp(CASE WHEN id=1 THEN ROW(a) ELSE ROW(b) END,ROW(b))', 'REF-14'],
	['function', 'int', 'btrecordcmp(rec(a),rec(b))', 'REF-15'],
	['funcarray', 'bool', 'ARRAY[rec(a)] < ARRAY[rec(b)]', 'REF-15'],
	['positional', 'int', 'btrecordcmp(wrap(a,1),wrap(b,1))', 'REF-16'],
	['named', 'int', 'btrecordcmp(wrap(z=>1,v=>a),wrap(z=>1,v=>b))', 'REF-16'],
	['omitted', 'int', 'btrecordcmp(wrap(v=>a),wrap(v=>b))', 'REF-16'],
	['unknown', 'int', 'btrecordcmp(mystery(a),mystery(b))', 'REF-15'],
	['scalar', 'int', 'width_bucket(a,ARRAY[b])', 'REF-17'],
	['row', 'int', 'width_bucket(ROW(a),ARRAY[ROW(b)])', 'REF-17'],
	['composite', 'int', 'width_bucket(x,ARRAY[y])', 'REF-17'],
	['domain', 'bool', 'record_lt(x::wrapped_ref, y::wrapped_ref)'],
	['least', 'wrapped', 'least(x,y)'],
	['sort', 'wrapped[]', 'array_sort(ARRAY[x,y])'],
	['nested', 'bool', 'ARRAY[ROW(ARRAY[x])::bundle] < ARRAY[ROW(ARRAY[y])::bundle]'])
{
	my ($key, $type, $expr, $group) = @$spec;
	rejected($key, "ALTER TABLE items ADD bad_$key $type GENERATED ALWAYS AS ($expr) STORED",
		"SELECT count(*) FROM pg_attribute WHERE attrelid='items'::regclass AND attname='bad_$key'", $group);
}

# Comparing the numeric fields is portable even though their containing
# records also have a regclass field. Check backfill and a new row.
migrate(q{
ALTER TABLE items
    ADD same bool GENERATED ALWAYS AS (record_eq(ROW(a), ROW(b))) STORED,
    ADD same_pair bool GENERATED ALWAYS AS (x = y) STORED,
    ADD cmp int GENERATED ALWAYS AS (btrecordcmp(ROW((x).n), ROW((y).n))) STORED,
    ADD span_cmp int GENERATED ALWAYS AS
        (range_cmp(int4range((x).n,NULL),int4range((y).n,NULL))) STORED,
    ADD pair_lt bool GENERATED ALWAYS AS (((x).n,id) < ((y).n,id+1)) STORED,
    ADD inside bool GENERATED ALWAYS AS (NULLIF(int4range(1,id+1),'empty'::int4range) @> (x).n) STORED,
    ADD choice int GENERATED ALWAYS AS
        (btrecordcmp(CASE WHEN record_eq(ROW(a),ROW(b)) THEN ROW(1) ELSE ROW(2) END,ROW(1))) STORED,
    ADD poly int GENERATED ALWAYS AS (btrecordcmp(wrap(z=>1,v=>(x).n),wrap(v=>(y).n))) STORED,
    ADD bucket int GENERATED ALWAYS AS (width_bucket((x).n,ARRAY[3,6])) STORED,
    ADD outrank int GENERATED ALWAYS AS (btrecordcmp(recint(a),recint(b))) STORED,
    ADD sorted amount[] GENERATED ALWAYS AS (array_sort(ARRAY[ROW((x).n)::amount,ROW((y).n)::amount])) STORED;
SELECT ddlsync.refresh_table('items');
INSERT INTO items(id,a,b,x,y,tag) VALUES (2,'beta','beta','(beta,2)','(beta,2)',0)});
for my $node ($pub, $sub)
{
	is($node->safe_psql('postgres', 'SELECT id,same,same_pair FROM items ORDER BY id'),
		"1|f|f\n2|t|t", 'REF-11.equal@' . $node->name . ' anonymous and named equality');
	is($node->safe_psql('postgres', 'SELECT id,pair_lt FROM items ORDER BY id'),
		"1|f\n2|t", 'REF-12.numeric@' . $node->name . ' second field breaks the numeric tie');
	is($node->safe_psql('postgres', 'SELECT id,inside FROM items ORDER BY id'),
		"1|f\n2|t", 'REF-13.numeric@' . $node->name . ' ordinary range containment');
	is($node->safe_psql('postgres', 'SELECT id,choice FROM items ORDER BY id'),
		"1|1\n2|0", 'REF-14.numeric@' . $node->name . ' CASE compares numeric record results');
	is($node->safe_psql('postgres', 'SELECT id,poly FROM items ORDER BY id'),
		"1|1\n2|0", 'REF-16.numeric@' . $node->name . ' numeric OUT with reordered and omitted inputs');
	is($node->safe_psql('postgres', 'SELECT id,bucket FROM items ORDER BY id'),
		"1|2\n2|0", 'REF-17.numeric@' . $node->name . ' thresholds compare numeric fields only');
	is($node->safe_psql('postgres', 'SELECT id,outrank FROM items ORDER BY id'),
		"1|-1\n2|0", 'REF-15.numeric@' . $node->name . ' numeric OUT fields with a regclass input');
	is($node->safe_psql('postgres', 'SELECT id,cmp,span_cmp,sorted FROM items ORDER BY id'),
		"1|1|1|{(2),(8)}\n2|0|0|{(2),(2)}", 'REF-11.numeric@' . $node->name . ' numeric comparison and sort');
}

# A local predicate on other columns is not rebuilt by changing tag.
target(q{
BEGIN;
SET LOCAL pg_ddlsync.allow_subscriber_ddl=on;
CREATE INDEX local_order ON items(id) WHERE btrecordcmp(ROW(a),ROW(b)) > 0;
COMMIT});
my $index = q{SELECT indexrelid FROM pg_index WHERE indexrelid='local_order'::regclass AND indisvalid};
my $original = target($index);
migrate(q{ALTER TABLE items ALTER tag TYPE bigint; UPDATE items SET tag=3000000000 WHERE id=1});
is(target($index), $original, 'REF-11.unrelated@index keeps the original local index');
is(target('SELECT pg_typeof(tag),tag FROM items WHERE id=1'), 'bigint|3000000000',
	'REF-11.unrelated@update update arrives after widening the unrelated column');

# The same comparison is initially numeric. Changing both operands turns
# it into a nonportable ordering in the rebuilt unique index.
migrate(q{
CREATE TABLE edges(id int PRIMARY KEY, a oid, b oid, tag int);
CREATE UNIQUE INDEX selected ON edges(tag) WHERE btrecordcmp(ROW(a),ROW(b)) > 0;
SELECT ddlsync.register_table('edges')});
my $change = 'ALTER TABLE edges ALTER a TYPE regclass, ALTER b TYPE regclass';
my $schema = "\\set table public.edges\n\\i tools/schema.sql";
rejected('rebuild', $change, $schema);
migrate(qq{
DROP INDEX selected;
CREATE UNIQUE INDEX selected ON edges(tag) WHERE record_eq(ROW(a),ROW(b));
$change;
INSERT INTO edges VALUES (1,'alpha','beta',9),(2,'alpha','beta',9)},
	'REF-11.rebuild@retry');
is(target($schema), source($schema), 'REF-11.rebuild@definition both types and predicate agree');
is(target('TABLE edges ORDER BY id'), "1|alpha|beta|9\n2|alpha|beta|9",
	'REF-11.rebuild@rows both rows fall outside the unique predicate');

# Both container functions use the local OID of each regclass value.
for my $kind (qw(array record))
{
	my ($ref, $key) = $kind eq 'array' ? ('ARRAY[r]', 'ARRAY[id]') : ('ROW(r)', 'ROW(id)');
	for my $variant (qw(plain extended))
	{
		my $case = "REF-18.$kind-$variant";
		my $table = "items_${kind}_$variant";
		my ($fn, $seed, $type) = $variant eq 'plain'
			? ("hash_$kind", '', 'int')
			: ("hash_${kind}_extended", ', 42', 'bigint');
		migrate(qq{
CREATE TABLE $table(id int PRIMARY KEY, r regclass);
SELECT ddlsync.register_table('$table');
INSERT INTO $table VALUES (1,'alpha')});
		my $probe = "SELECT $fn($ref$seed) FROM $table";
		isnt(source($probe), target($probe), "$case\@local");
		my $state = "SELECT count(*) FROM pg_attribute WHERE attrelid='$table'::regclass AND attname='bad'";
		rejected("$kind-$variant",
			"ALTER TABLE $table ADD bad $type GENERATED ALWAYS AS ($fn($ref$seed)) STORED",
			$state, 'REF-18');

		my $expr = "$fn($key$seed)";
		migrate(qq{
ALTER TABLE $table ADD bucket $type GENERATED ALWAYS AS ($expr) STORED;
INSERT INTO $table(id,r) VALUES (2,'beta')}, "$case\@applied");
		is(target($state), '0', "$case\@absent");
		my $want = source("SELECT id,r,$expr FROM (VALUES (1,'alpha'),(2,'beta')) v(id,r) ORDER BY id");
		my $rows = "SELECT id,r,bucket FROM $table ORDER BY id";
		is(source($rows), $want, "$case\@rows-pub");
		is(target($rows), $want, "$case\@rows-sub");
	}
}

$sub->stop;
$pub->stop;
done_testing();
