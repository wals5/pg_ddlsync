# Copyright (c) 2026, PostgreSQL Global Development Group

# Check how locale and input settings affect replay and subsequent writes.
use strict;
use warnings FATAL => 'all';
use Test::More;
use PostgreSQL::Test::Utils qw(check_pg_config);
use t::DDLSync qw(node subscribe check_payment);

my @init = (extra => ['--encoding=UTF8', '--locale=C']);
my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES', @init);
my $sub = node('sub', '', @init);
sub publish { $pub->safe_psql('postgres', shift); }
sub target { $sub->safe_psql('postgres', shift); }

# A worker can commit disable_on_error before releasing the publisher slot.
sub resume_apply
{
	$sub->poll_query_until('postgres', q{SELECT NOT EXISTS (
SELECT FROM pg_stat_subscription WHERE subname='regional' AND pid IS NOT NULL)})
	  or die 'apply worker did not stop';
	$pub->poll_query_until('postgres',
		"SELECT NOT active FROM pg_replication_slots WHERE slot_name='regional'")
	  or die 'old sender did not stop';
	target('ALTER SUBSCRIPTION regional ENABLE');
}

sub blocked
{
	my ($id, $sql, $error, $label) = @_;
	my $offset = -s $sub->logfile;
	publish("$sql; INSERT INTO payments VALUES ($id)");
	$sub->poll_query_until('postgres', qq{
SELECT NOT subenabled OR EXISTS (SELECT FROM payments WHERE id=$id)
FROM pg_subscription WHERE subname='regional'})
	  or die "timed out waiting for payment $id";
	is(target('SELECT subenabled FROM pg_subscription'), 'f', "$label-disabled subscription disabled");
	ok($sub->log_contains($error, $offset), "$label-error apply identifies the invalid input");
	is(target("SELECT count(*) FROM payments WHERE id=$id"), 0, "$label-pending payment is queued");
}

my $us = "ALTER DATABASE postgres SET lc_monetary = 'en_US.UTF-8'";
my $de = "ALTER DATABASE postgres SET lc_monetary = 'de_DE.UTF-8'";
my $english = !$pub->psql('postgres', $us);
my $money = $english && !$sub->psql('postgres', $de);
publish("ALTER DATABASE postgres SET IntervalStyle = 'sql_standard'");
target("ALTER DATABASE postgres SET IntervalStyle = 'iso_8601'");
my $xml = check_pg_config('#define USE_LIBXML 1');
if ($xml)
{
	# Leave this table unregistered to isolate native text replication.
	$_->safe_psql('postgres', 'CREATE TABLE native_xml(id int PRIMARY KEY, v xml)')
	  for ($pub, $sub);
	publish('ALTER DATABASE postgres SET xmloption = content');
}
subscribe($pub, $sub, 'regional', undef, 'WITH (disable_on_error = true)');
publish(q{
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments');
INSERT INTO payments VALUES (0)});
check_payment($sub, 'regional', 0);

subtest 'LOCALE-01.money' => sub {
	plan skip_all => 'requires en_US.UTF-8 and de_DE.UTF-8' unless $money;
	isnt(target('SHOW lc_monetary'), publish('SHOW lc_monetary'), 'LOCALE-01.money@locales different monetary formats');
	blocked(1, q{
CREATE TABLE prices(id int PRIMARY KEY, amount money);
SELECT ddlsync.register_table('prices');
INSERT INTO prices VALUES (1,1234.56::money)}, qr/invalid input syntax for type money/, 'LOCALE-01.money@apply');
	is(target('SELECT count(*) FROM prices'), 0, 'LOCALE-01.money@rollback no misinterpreted amount was committed');
	target($us);
	resume_apply();
	check_payment($sub, 'regional', 1, 'LOCALE-01.money@retry');
	# Only the DDL session uses a decimal comma. An en_US reader can
	# silently interpret the Argentine dollar amount "$ 12,34" as 1234.
	my $locale = 'es_AR.UTF-8';
	$locale = 'de_DE.UTF-8' if $pub->psql('postgres', "SET lc_monetary = '$locale'");
	is(publish(qq{
SET lc_monetary = '$locale';
ALTER TABLE prices ADD COLUMN fee money DEFAULT '12,34';
SHOW lc_monetary}), $locale, 'LOCALE-01.money@restore restore the DDL session monetary format');
	publish(q{
INSERT INTO prices VALUES (2,(-9.87)::money);
INSERT INTO payments VALUES (2)});
	check_payment($sub, 'regional', 2);
	is($_->safe_psql('postgres', 'SELECT id,amount::numeric,fee::numeric FROM prices ORDER BY id'),
		"1|1234.56|12.34\n2|-9.87|12.34", 'MIX-08.money@' . $_->name . ' historical and new amounts')
	  for ($pub, $sub);
};

subtest 'LOCALE-02.collation' => sub {
	plan skip_all => 'requires ICU' unless check_pg_config('#define USE_ICU 1');
	my $rules = "provider=icu,locale='und-u-ks-level2',deterministic=false";
	my $expr = "name COLLATE customer_sort = 'apple'";
	publish("CREATE COLLATION customer_sort ($rules)");
	target("CREATE COLLATION customer_sort (provider=libc,locale='C')");
	publish(qq{
CREATE TABLE labels(id int PRIMARY KEY, name text COLLATE customer_sort UNIQUE);
CREATE TABLE choices(id int PRIMARY KEY, name text, hit boolean GENERATED ALWAYS AS ($expr) STORED);
SELECT ddlsync.register_table('labels');
SELECT ddlsync.register_table('choices');
INSERT INTO labels VALUES (1,'Zebra'),(2,'apple');
INSERT INTO choices VALUES (1,'APPLE');
INSERT INTO payments VALUES (3)});
	check_payment($sub, 'regional', 3);
	my $report = "\\set table public.labels\n\\i tools/schema.sql";
	isnt(target($report), publish($report), 'LOCALE-02.collation@report comparison reveals different collation providers');
	# Only the generation expression references customer_sort on this table.
	my $choices = "\\set table public.choices\n\\i tools/schema.sql";
	my $stored = 'SELECT id,hit FROM choices ORDER BY id';
	is(publish($stored), '1|t', 'LOCALE-02.expression@pub ICU matches the case variant');
	is(target($stored), '1|f', 'LOCALE-02.expression@sub libc stores a different result');
	isnt(target($choices), publish($choices), 'LOCALE-02.expression@report report exposes the expression collation mismatch');
	my $order = "SELECT string_agg(name,',' ORDER BY name) FROM labels";
	my $probe = q{
BEGIN;
WITH added AS (
  INSERT INTO labels VALUES (4,'APPLE') ON CONFLICT DO NOTHING RETURNING id)
SELECT count(*) FROM added;
ROLLBACK};
	is(publish($order), 'apple,Zebra', 'LOCALE-02.collation@order-pub ICU sorts by letters');
	is(target($order), 'Zebra,apple', 'LOCALE-02.collation@order-sub libc C sorts by bytes');
	is(publish($probe), 0, 'LOCALE-02.collation@unique-pub ICU rejects the duplicate');
	is(target($probe), 1, 'LOCALE-02.collation@unique-sub libc C permits a different case');

	# Quiesce the writer for repair. Simulate an outdated recorded version
	# without requiring a second ICU installation.
	target(qq{
BEGIN;
SET LOCAL pg_ddlsync.allow_subscriber_ddl = on;
ALTER TABLE labels ALTER COLUMN name TYPE text COLLATE "C";
ALTER TABLE choices ALTER COLUMN hit SET EXPRESSION AS (name = 'apple');
DROP COLLATION customer_sort;
CREATE COLLATION customer_sort ($rules,version='0');
ALTER TABLE labels ALTER COLUMN name TYPE text COLLATE customer_sort;
ALTER TABLE choices ALTER COLUMN hit SET EXPRESSION AS ($expr);
COMMIT});
	my $current = q{
SELECT collversion=pg_collation_actual_version(oid)
FROM pg_collation WHERE oid='customer_sort'::regcollation};
	is(target($current), 'f', 'LOCALE-02.collation@stale recorded and installed ICU versions disagree');
	isnt(target($report), publish($report), 'LOCALE-02.collation@version comparison includes the recorded version');
	target('REINDEX TABLE labels; ALTER COLLATION customer_sort REFRESH VERSION');
	is(target($current), 't', 'LOCALE-02.collation@rebuild version current after rebuilding the index');
	is(target($report), publish($report), 'LOCALE-02.collation@repair collation definitions agree after repair');
	is(target($choices), publish($choices), 'LOCALE-02.expression@repair expression collations agree after repair');
	publish(q{
ALTER TABLE labels ADD COLUMN active boolean DEFAULT true;
INSERT INTO labels VALUES (3,'banana',false);
INSERT INTO choices VALUES (2,'Apple');
INSERT INTO payments VALUES (4)});
	check_payment($sub, 'regional', 4);
	for my $node ($pub, $sub)
	{
		is($node->safe_psql('postgres', 'SELECT id,name,active FROM labels ORDER BY name'),
			"2|apple|t\n3|banana|f\n1|Zebra|t", 'LOCALE-02.collation@rows-' . $node->name . ' matching backfill and ordering on old and new rows');
		is($node->safe_psql('postgres', $probe), 0, 'LOCALE-02.collation@unique-after-' . $node->name . ' matching uniqueness after repair');
		is($node->safe_psql('postgres', $stored), "1|t\n2|t", 'LOCALE-02.expression@rows-' . $node->name . ' rewritten and new stored values agree');
	}
};

subtest 'LOCALE-03.range' => sub {
	plan skip_all => 'requires ICU' unless check_pg_config('#define USE_ICU 1');
	publish("CREATE COLLATION band_sort (provider=icu,locale='und-u-ks-level2',deterministic=false)");
	target("CREATE COLLATION band_sort (provider=libc,locale='C')");
	for my $node ($pub, $sub)
	{
		$node->safe_psql('postgres', q{
CREATE TYPE band AS RANGE (subtype=text, collation=band_sort, multirange_type_name=bands);
CREATE TYPE exact_band AS RANGE (subtype=text, collation="C")});
	}
	publish(q{
CREATE TABLE intervals(id int PRIMARY KEY, v band,
    hit boolean GENERATED ALWAYS AS (v @> 'B'::text) STORED);
CREATE TABLE grouped(id int PRIMARY KEY, v bands[]);
CREATE TABLE aligned(id int PRIMARY KEY, v exact_band);
SELECT ddlsync.register_table('intervals');
SELECT ddlsync.register_table('grouped');
SELECT ddlsync.register_table('aligned');
INSERT INTO intervals VALUES (1, '[a,z]');
INSERT INTO payments VALUES (5)});
	check_payment($sub, 'regional', 5);
	for my $table (qw(intervals grouped aligned))
	{
		my $report = "\\set table public.$table\n\\i tools/schema.sql";
		my ($a, $b) = (publish($report), target($report));
		if ($table eq 'aligned')
		{
			is($a, $b, 'LOCALE-03.range@aligned matching range collations agree');
			next;
		}
		like($a, qr/"range collation", "public\.band_sort"/, "LOCALE-03.range\@$table-name names the range collation");
		like($a, qr/collation public\.band_sort.*provider\\": \\"i\\".*recorded/, "LOCALE-03.range\@$table-provider includes ICU and version");
		isnt($a, $b, "LOCALE-03.range\@$table-report exposes the provider mismatch");
	}
	my $value = 'SELECT hit FROM intervals';
	is(publish($value), 't', 'LOCALE-03.range@pub ICU includes B in the range');
	is(target($value), 'f', 'LOCALE-03.range@sub byte ordering excludes B from the same range');
};

subtest 'LOCALE-04.interval' => sub {
	is(target('SHOW IntervalStyle'), 'iso_8601', 'LOCALE-04.interval@style subscriber uses ISO intervals');
	publish(q{
CREATE TABLE periods(id int PRIMARY KEY);
SELECT ddlsync.register_table('periods');
INSERT INTO periods VALUES (1)});
	my $add = q{ALTER TABLE periods
  ADD COLUMN v interval day to second(2) DEFAULT '+1 -23:59:59.9999',
  ADD COLUMN y interval year to month DEFAULT '-1-2',
  ADD COLUMN u interval DEFAULT 'infinity'};
	is(publish("BEGIN; $add; SHOW IntervalStyle; ROLLBACK; SHOW IntervalStyle"),
		"sql_standard\nsql_standard", 'LOCALE-04.interval@rollback source style survives DDL and rollback');
	is(publish("$add; SHOW IntervalStyle"), 'sql_standard', 'LOCALE-04.interval@commit source style survives commit');
	publish(q{
INSERT INTO periods(id) VALUES (2);
ALTER TABLE periods ALTER v SET DEFAULT '-2 +01:02:03.4567', ALTER u SET DEFAULT '-infinity';
INSERT INTO periods(id) VALUES (3);
INSERT INTO periods VALUES (4,'-2 +23:59:59.995','+3-5','1 day');
INSERT INTO payments VALUES (6)});
	check_payment($sub, 'regional', 6);
	my $values = q{SELECT id, interval_send(v), interval_send(y), interval_send(u)
FROM periods ORDER BY id};
	is(target($values), publish($values), 'LOCALE-04.interval@rows mixed signs, rounding and infinities match byte for byte');
	my $defs = q{SET IntervalStyle = 'postgres';
SELECT attname, format_type(atttypid, atttypmod), pg_get_expr(adbin, adrelid)
FROM pg_attrdef JOIN pg_attribute ON attrelid=adrelid AND attnum=adnum
WHERE adrelid='periods'::regclass ORDER BY attnum};
	is(target($defs), publish($defs), 'LOCALE-04.interval@catalog interval field ranges, precision and defaults match');
};

subtest 'LOCALE-05.xml' => sub {
	plan skip_all => 'XML requires libxml' unless $xml;
	publish(q{
CREATE TABLE fragments(id int PRIMARY KEY);
SELECT ddlsync.register_table('fragments');
INSERT INTO fragments VALUES (1);
INSERT INTO payments VALUES (7)});
	check_payment($sub, 'regional', 7);
	for my $case (
		[8, 'native_xml', q{INSERT INTO native_xml VALUES (1,'<a/><b/>')},
		 'SELECT count(*) FROM native_xml'],
		[9, 'fragments', q{ALTER TABLE fragments ADD COLUMN v xml DEFAULT '<a/><b/>'},
		 q{SELECT count(*) FROM pg_attribute WHERE attrelid='fragments'::regclass AND attname='v'}])
	{
		my ($id, $table, $sql, $count) = @$case;
		# Start a fresh worker with the incompatible setting for each path.
		target('ALTER SUBSCRIPTION regional DISABLE');
		target('ALTER DATABASE postgres SET xmloption = document');
		resume_apply();
		my $label = $table eq 'native_xml' ? 'LOCALE-05.xml@native' : 'LOCALE-05.xml@alter';
		blocked($id, $sql, qr/invalid XML document/, $label);
		is(target($count), 0, "$label-rollback $table change rolled back");
		target('ALTER DATABASE postgres SET xmloption = content');
		resume_apply();
		check_payment($sub, 'regional', $id, "$label-retry");
		is(target("SELECT id,v::text FROM $table"), '1|<a/><b/>', "$label-rows $table fragment after retry");
	}
};

subtest 'LOCALE-06 database collation' => sub {
	plan skip_all => 'requires en_US.UTF-8' unless $english;
	# Only the comparison uses a collation. Neither column is collatable.
	my $setup = q{
CREATE TABLE ranks(id int PRIMARY KEY, hit boolean GENERATED ALWAYS AS
    ((id::text || 'a') COLLATE "default" < (id::text || 'Z')) STORED);
SELECT ddlsync.register_table('ranks');
INSERT INTO ranks(id) VALUES (1);
CREATE TABLE implicit_ranks(id int PRIMARY KEY, hit boolean GENERATED ALWAYS AS
    ((id::text || 'a') < (id::text || 'Z')) STORED);
SELECT ddlsync.register_table('implicit_ranks');
INSERT INTO implicit_ranks(id) VALUES (1);
CREATE TABLE quantities(id int PRIMARY KEY CHECK (id > 0));
SELECT ddlsync.register_table('quantities');
CREATE TABLE fixed_ranks(id int PRIMARY KEY, hit boolean GENERATED ALWAYS AS
    ((id::text || 'a') COLLATE "C" < (id::text || 'Z')) STORED);
SELECT ddlsync.register_table('fixed_ranks');
CREATE TABLE rank_keys(id int PRIMARY KEY);
CREATE INDEX rank_text ON rank_keys ((id::text COLLATE "default"));
SELECT ddlsync.register_table('rank_keys');
CREATE TABLE words(id int PRIMARY KEY, label text);
SELECT ddlsync.register_table('words')};
	# The outer equality on LEAST/GREATEST uses C. Only the choice of
	# the winning string can expose the database default.
	my @comparisons = (
		['any', q{%s < ANY (ARRAY['1Z','1A'])}],
		['all', q{%s < ALL (ARRAY['1Z','1z'])}],
		['row', q{(id, %s) < (id, '1Z')}],
		['least', q{least(%s, '1Z') COLLATE "C" = '1a'}],
		['greatest', q{greatest(%s, '1Z') COLLATE "C" = '1Z'}]);
	my @cases = (['default', 'ranks'], ['implicit', 'implicit_ranks']);
	for my $case (@comparisons)
	{
		my ($key, $comparison) = @$case;
		push @cases, [$key, "ranks_$key"];
		for my $fixed ('', 'fixed_')
		{
			my $name = "${fixed}ranks_$key";
			my $left = q{(id::text || 'a')};
			$left .= ' COLLATE "C"' if $fixed;
			my $expr = sprintf($comparison, $left);
			$setup .= qq{;
CREATE TABLE $name(id int PRIMARY KEY, hit boolean GENERATED ALWAYS AS ($expr) STORED);
SELECT ddlsync.register_table('$name');
INSERT INTO $name(id) VALUES (1)};
		}
	}
	publish("$setup; INSERT INTO payments VALUES (10)");
	check_payment($sub, 'regional', 10);
	target("CREATE DATABASE english TEMPLATE template0 LOCALE 'en_US.UTF-8'");
	$sub->safe_psql('english', q{
CREATE EXTENSION pg_ddlsync;
CREATE PUBLICATION p_biz FOR ALL TABLES;
SET pg_ddlsync.require_ready_slot = off;
} . $setup);
	for my $case (@cases)
	{
		my ($key, $table) = @$case;
		my $id = "LOCALE-06.$key";
		my $value = "SELECT hit FROM $table WHERE id=1";
		is(publish($value), 'f', "$id\@source C sorts Z before a");
		is(target($value), 'f', "$id\@aligned matching locales store the same result");
		is($sub->safe_psql('english', $value), 't', "$id\@english English sorts a before Z");
		my $report = "\\set table public.$table\n\\i tools/schema.sql";
		my $source = publish($report);
		my $other = $sub->safe_psql('english', $report);
		is(target($report), $source, "$id\@match matching locales give identical reports");
		like($other, qr/collation \\"default\\".*locale\\": \\"en_US/,
			"$id\@locale the report names the database locale used by the comparison");
		isnt($other, $source, "$id\@report the generation expression alone exposes the mismatch");
	}
	for my $case (@comparisons)
	{
		my $key = $case->[0];
		my $id = "LOCALE-06.$key";
		my $table = "fixed_ranks_$key";
		my $query = "SELECT hit FROM $table WHERE id=1";
		is_deeply([publish($query), $sub->safe_psql('english', $query)], ['f', 'f'],
			"$id\@value fixed C comparison sorts Z before a on both nodes");
		my $report = "\\set table public.$table\n\\i tools/schema.sql";
		is($sub->safe_psql('english', $report), publish($report),
			"$id\@fixed fixed C comparison gives matching reports");
	}
	my $control = "\\set table public.words\n\\i tools/schema.sql";
	isnt($sub->safe_psql('english', $control), publish($control),
		'LOCALE-06.default@column a text column exposes the locale mismatch');
	my $integer = "\\set table public.quantities\n\\i tools/schema.sql";
	is($sub->safe_psql('english', $integer), publish($integer),
		'LOCALE-06.default@integer integer comparisons are independent of the database locale');
	my $fixed = "\\set table public.fixed_ranks\n\\i tools/schema.sql";
	is($sub->safe_psql('english', $fixed), publish($fixed),
		'LOCALE-06.default@fixed explicit C ordering agrees across database locales');
	my $index = "\\set table public.rank_keys\n\\i tools/schema.sql";
	isnt($sub->safe_psql('english', $index), publish($index),
		'LOCALE-06.default@index the index key alone exposes the mismatch');
};

subtest 'LOCALE-07 database ICU rules' => sub {
	plan skip_all => 'requires ICU' unless check_pg_config('#define USE_ICU 1');
	my @dbs = ('standard_icu', 'tailored_icu');
	for my $db (@dbs)
	{
		my $rules = $db eq 'tailored_icu' ? "ICU_RULES '&Z<a'" : '';
		target("CREATE DATABASE $db TEMPLATE template0 LOCALE_PROVIDER icu ICU_LOCALE 'en' $rules");
		$sub->safe_psql($db, q{
CREATE EXTENSION pg_ddlsync;
CREATE PUBLICATION p_biz FOR ALL TABLES;
SET pg_ddlsync.require_ready_slot = off;
CREATE TABLE labels(id int PRIMARY KEY, label text);
CREATE TABLE ranks(id int PRIMARY KEY, hit boolean GENERATED ALWAYS AS
    ((id::text || 'a') < (id::text || 'Z')) STORED);
CREATE TABLE fixed_labels(id int PRIMARY KEY, label text COLLATE "C",
    hit boolean GENERATED ALWAYS AS (label < 'Z') STORED);
SELECT ddlsync.register_table('labels');
SELECT ddlsync.register_table('ranks');
SELECT ddlsync.register_table('fixed_labels');
INSERT INTO labels(id, label) VALUES (1, 'a');
INSERT INTO ranks(id) VALUES (1);
INSERT INTO fixed_labels(id, label) VALUES (1, 'a')});
	}
	my $both = sub { my ($sql) = @_; return map { $sub->safe_psql($_, $sql) } @dbs };
	my @settings = $both->(q{
SELECT datlocprovider, datlocale, datcollate, datctype, datcollversion
FROM pg_database WHERE datname = current_database()});
	is($settings[1], $settings[0], 'LOCALE-07.rules@settings provider, locale and version agree');
	# Keep the column and expression on separate tables so neither can
	# supply the other's database collation to the schema report.
	for my $case (['rules', 'labels', q{label < 'Z'}], ['expression', 'ranks', 'hit'])
	{
		my ($key, $table, $comparison) = @$case;
		my $id = "LOCALE-07.$key";
		is_deeply([$both->("SELECT $comparison FROM $table")], ['t', 'f'],
			"$id\@values the database rule reverses the comparison");
		my ($base, $custom) = $both->("\\set table public.$table\n\\i tools/schema.sql");
		like($custom, qr/collation \\"default\\".*rules\\": \\"&Z<a\\"/,
			"$id\@rules the report identifies the custom database rule");
		isnt($custom, $base, "$id\@report the database rule alone changes the report");
	}
	is_deeply([$both->('SELECT hit FROM fixed_labels')], ['f', 'f'],
		'LOCALE-07.rules@fixed-values C ordering agrees across databases');
	my ($left, $right) = $both->("\\set table public.fixed_labels\n\\i tools/schema.sql");
	is($left, $right, 'LOCALE-07.rules@fixed-report a fixed collation gives matching reports');
};

subtest 'LOCALE-08 function input collation' => sub {
	plan skip_all => 'requires ICU' unless check_pg_config('#define USE_ICU 1');
	my @dbs = qw(en tr);
	for my $db (@dbs)
	{
		target("CREATE DATABASE $db TEMPLATE template0 LOCALE_PROVIDER icu ICU_LOCALE '$db'");
		$sub->safe_psql($db, q{
CREATE EXTENSION pg_ddlsync;
CREATE PUBLICATION p_biz FOR ALL TABLES;
SET pg_ddlsync.require_ready_slot = off;
CREATE TABLE docs(id int PRIMARY KEY,
    code text COLLATE "C" GENERATED ALWAYS AS (lower(chr(id+72))) STORED);
CREATE TABLE fixed(id int PRIMARY KEY,
    code text COLLATE "C" GENERATED ALWAYS AS (lower(chr(id+72) COLLATE "C")) STORED);
CREATE TABLE counts(id int PRIMARY KEY, val int GENERATED ALWAYS AS (abs(id)) STORED);
SELECT ddlsync.register_table('docs');
SELECT ddlsync.register_table('fixed');
SELECT ddlsync.register_table('counts');
INSERT INTO docs(id) VALUES (1);
INSERT INTO fixed(id) VALUES (1)});
	}
	my $both = sub { my ($sql) = @_; return map { $sub->safe_psql($_, $sql) } @dbs };
	my $bytes = q{SELECT encode(convert_to(code,'UTF8'),'hex') FROM};
	is_deeply([$both->("$bytes docs")], ['69', 'c4b1'], 'LOCALE-08.lower@values');
	my ($en, $tr) = $both->("\\set table public.docs\n\\i tools/schema.sql");
	like($tr, qr/collation \\"default\\".*locale\\": \\"tr\\"/, 'LOCALE-08.lower@locale');
	isnt($tr, $en, 'LOCALE-08.lower@report');
	is_deeply([$both->("$bytes fixed")], ['69', '69'], 'LOCALE-08.lower@fixed-values');
	for my $table (qw(fixed counts))
	{
		my ($a, $b) = $both->("\\set table public.$table\n\\i tools/schema.sql");
		is($b, $a, "LOCALE-08.lower\@$table");
	}
};

$sub->stop;
$pub->stop;
done_testing();
