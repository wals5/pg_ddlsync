# Copyright (c) 2026, PostgreSQL Global Development Group

# Include 20 tables in P2. Request the 10,000-table workload explicitly.
use strict;
use warnings FATAL => 'all';
use Test::More;
use Time::HiRes qw(time);
use t::DDLSync qw(node subscribe);

my $mode = $ENV{PG_DDLSYNC_SCALE} // ($ENV{PG_DDLSYNC_LOAD} ? 'smoke' : '');
plan skip_all => 'set PG_DDLSYNC_SCALE=smoke or full for the wide-table workload'
  unless length $mode;
die 'PG_DDLSYNC_SCALE must be smoke or full'
  unless $mode eq 'smoke' || $mode eq 'full';
my $tables = $mode eq 'full' ? 10000 : 20;
my $width = 64;
my $last_attnum = $width + 1;  # id is column 1, v1 is column 2
my $pub = node('source', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sink');
subscribe($pub, $sub, 'scale', undef, 'WITH (disable_on_error = true)');

# Each generated statement group commits separately so the transaction
# does not have to retain relation locks for the entire inventory.
my $columns = join(', ', map { "v$_ int" } 1 .. $width);
my $values = join(', ', map { "%1\$s + $_" } 1 .. $width);
my $start = time;
$pub->safe_psql('postgres', qq{
SELECT format(\$sql\$
    CREATE TABLE wide_%1\$s (id int PRIMARY KEY, $columns);
    CREATE INDEX ON wide_%1\$s (v1);
    CREATE INDEX ON wide_%1\$s (v$width, v1);
    SELECT ddlsync.register_table('wide_%1\$s');
    INSERT INTO wide_%1\$s VALUES (1, $values)
\$sql\$, i) FROM generate_series(1,$tables) i
\\gexec
SELECT format(\$sql\$
    ALTER TABLE wide_%1\$s ADD COLUMN fee int NOT NULL DEFAULT %1\$s;
    INSERT INTO wide_%1\$s VALUES (2, $values, 0)
\$sql\$, i) FROM generate_series(1,$tables) i
\\gexec
});
my $written = time;
$pub->wait_for_catchup('scale');
diag(sprintf('%d tables, %d data columns, write %.3fs, catch-up %.3fs',
	$tables, $width, $written - $start, time - $written));

# Count scans in the issuing backend so the checks do not depend on timing.
my ($scans, $attrs) = split /\|/, $pub->safe_psql('postgres', q{
BEGIN;
ALTER PUBLICATION p_biz SET (publish_generated_columns = 'stored');
SELECT pg_stat_get_xact_numscans('pg_publication'::regclass),
       pg_stat_get_xact_tuples_returned('pg_attribute_relid_attnum_index'::regclass);
ROLLBACK});
cmp_ok($scans, '<', $tables,
	'LOAD-05.source@publication changing one option avoids a publication scan per table');
cmp_ok($attrs, '<', $tables * $width,
	'LOAD-05.source@columns checking generated columns avoids loading every attribute');
cmp_ok($pub->safe_psql('postgres', q{
BEGIN;
ALTER PUBLICATION p_biz SET (publish = 'insert');
ALTER PUBLICATION p_biz SET ALL TABLES;
SELECT pg_stat_get_xact_numscans('pg_publication'::regclass);
ROLLBACK}), '<', $tables,
	'LOAD-05.source@routes comparing old and new routes avoids a scan per table');
is($pub->safe_psql('postgres', q{
BEGIN;
CREATE SCHEMA spare;
ALTER SCHEMA spare RENAME TO renamed;
SELECT pg_stat_get_xact_numscans('ddlsync.managed_tables'::regclass);
ROLLBACK}), '0',
	'LOAD-05.source@schema renaming an empty schema leaves the registry unscanned');

my $fields = join(' AND ', map { "v$_ = %1\$s + $_" } 1 .. $width);
for my $node ($pub, $sub)
{
	my $name = $node->name;
	is($node->safe_psql('postgres', qq{
SELECT count(*) FROM ddlsync.managed_tables;
SELECT count(*) FROM generate_series(1,$tables) i
JOIN ddlsync.managed_tables m ON m.relid = to_regclass('wide_' || i)
JOIN pg_attribute a ON a.attrelid=m.relid AND a.attname='fee' AND a.attnotnull
JOIN pg_attrdef d ON d.adrelid=m.relid AND d.adnum=a.attnum
WHERE pg_get_expr(d.adbin,d.adrelid) = i::text
  AND (SELECT count(*) = 3
          AND bool_or(k.indisprimary AND k.indkey = '1')
          AND bool_or(NOT k.indisunique AND k.indkey = '2')
          AND bool_or(NOT k.indisunique AND k.indnkeyatts = 2 AND k.indkey = '$last_attnum 2')
       FROM pg_index k WHERE k.indrelid=m.relid AND k.indisvalid)
}), "$tables\n$tables", "LOAD-05.$name\@metadata registrations, defaults and valid indexes with ordered keys");
	is($node->safe_psql('postgres', qq{
SELECT format(\$sql\$
    SELECT 'wide_%1\$s' FROM wide_%1\$s
    HAVING count(*) <> 2 OR count(DISTINCT id) FILTER (WHERE
        $fields AND ((id=1 AND fee=%1\$s) OR (id=2 AND fee=0))) <> 2
\$sql\$, i) FROM generate_series(1,$tables) i
\\gexec
}), '', "LOAD-05.$name\@rows historical values and new writes across all columns");
	diag("$name database bytes " . $node->safe_psql('postgres',
		'SELECT pg_database_size(current_database())'));
}
my ($stats, $running) = split /\n/, $sub->safe_psql('postgres', q{
SELECT apply_error_count, sync_table_error_count
FROM pg_stat_subscription_stats WHERE subname = 'scale';
SELECT subenabled AND EXISTS (
    SELECT FROM pg_stat_subscription WHERE subid = s.oid AND worker_type = 'apply' AND pid IS NOT NULL)
FROM pg_subscription s WHERE subname = 'scale'});
is($stats, '0|0', 'LOAD-05.errors@stats no replay errors');
is($running, 't', 'LOAD-05.errors@worker the subscription still has an active apply worker');
$sub->stop;
$pub->stop;
done_testing();
