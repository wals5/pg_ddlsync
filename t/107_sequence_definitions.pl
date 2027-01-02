# Copyright (c) 2026, PostgreSQL Global Development Group

# Identity takes its sequence type from the column. A serial sequence is
# independent, and its ownership can outlive the column's nextval default.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe wait_ready);

sub report
{
	my ($node, $table) = @_;
	return $node->safe_psql('postgres', "\\set table public.$table\n\\i tools/schema.sql");
}

my $tables = q{
CREATE TABLE orders(id serial PRIMARY KEY, code int NOT NULL);
CREATE TABLE markers(id int PRIMARY KEY)};
my $pub = node('pub', "$tables; CREATE PUBLICATION p_biz FOR ALL TABLES");
my $sub = node('sub', "$tables; ALTER SEQUENCE orders_id_seq OWNED BY NONE");
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');

for my $type (qw(smallint bigint))
{
	my $id = "SEQ-03.$type";
	my $table = "items_$type";
	my $seq = "${table}_id_seq";
	$pub->safe_psql('postgres', qq{
CREATE TABLE $table(id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY);
ALTER SEQUENCE $seq AS $type});
	like(report($pub, $table), qr/"identity sequence type", "$type"/, "$id\@type");
	my $events = "SELECT count(*) FROM ddlsync.ddl_channel WHERE table_name='$table'";
	# Keep a faulty registration from stopping apply in the bigint case.
	my ($rc, undef, $err) = $pub->psql('postgres', qq{\\set VERBOSITY verbose
BEGIN; SELECT ddlsync.register_table('$table'); ROLLBACK});
	ok($rc && $err =~ /0A000:.*identity sequence.*$seq.*$type/, "$id\@error") or diag $err;
	is($pub->safe_psql('postgres', qq{
SELECT count(*) FROM ddlsync.managed_tables WHERE relid='$table'::regclass;
$events}), "0\n0", "$id\@rollback");

	$pub->safe_psql('postgres', qq{
ALTER SEQUENCE $seq AS integer;
SELECT ddlsync.register_table('$table');
INSERT INTO $table DEFAULT VALUES});
	$pub->wait_for_catchup('sales');
	is(report($sub, $table), report($pub, $table), "$id\@retry");
	# Model a legacy installation with an existing mismatched registration.
	($rc, undef, $err) = $pub->psql('postgres', qq{\\set VERBOSITY verbose
BEGIN;
SET LOCAL pg_ddlsync.enabled=off;
ALTER SEQUENCE $seq AS $type;
SET LOCAL pg_ddlsync.enabled=on;
SELECT ddlsync.refresh_table('$table');
ROLLBACK});
	ok($rc && $err =~ /0A000:.*identity sequence.*$seq.*$type/, "$id\@refresh") or diag $err;
	is($pub->safe_psql('postgres', $events), 1, "$id\@events");

	$pub->safe_psql('postgres', qq{
ALTER TABLE $table ALTER COLUMN id TYPE bigint;
INSERT INTO $table DEFAULT VALUES});
	$pub->wait_for_catchup('sales');
	my $state = qq{
SELECT seqtypid::regtype, seqmax FROM pg_sequence WHERE seqrelid='$seq'::regclass;
SELECT id FROM $table ORDER BY id};
	for my $n ($pub, $sub)
	{
		is($n->safe_psql('postgres', $state), "bigint|9223372036854775807\n1\n2",
			"$id\@" . $n->name);
	}
}

$pub->safe_psql('postgres', q{
CREATE TABLE tickets(id serial PRIMARY KEY);
ALTER SEQUENCE tickets_id_seq AS bigint;
SELECT ddlsync.register_table('tickets');
INSERT INTO tickets DEFAULT VALUES;
SELECT ddlsync.register_table('orders');
INSERT INTO orders(code) VALUES (100);
INSERT INTO markers VALUES (1)});
$pub->wait_for_catchup('sales');
is($sub->safe_psql('postgres', q{
SELECT seqtypid::regtype FROM pg_sequence WHERE seqrelid='tickets_id_seq'::regclass;
TABLE tickets}), "bigint\n1", 'SEQ-03.serial@independent');
is($sub->safe_psql('postgres', q{TABLE orders; TABLE markers}), "1|100\n1", 'OPS-05.detached@rows');
my $binding = qr/"sequence public\.orders_id_seq", "owned by", "id"/;
like(report($pub, 'orders'), $binding, 'OPS-05.detached@owner');
unlike(report($sub, 'orders'), $binding, 'OPS-05.detached@missing');
isnt(report($sub, 'orders'), report($pub, 'orders'), 'OPS-05.detached@report');

# The unchanged default alone does not tell us if DROP COLUMN frees the name.
my $offset = -s $sub->logfile;
$pub->safe_psql('postgres', q{
BEGIN;
ALTER TABLE orders DROP COLUMN id;
ALTER TABLE orders ALTER COLUMN code ADD GENERATED ALWAYS AS IDENTITY
    (SEQUENCE NAME public.orders_id_seq);
INSERT INTO markers VALUES (2);
COMMIT});
$sub->poll_query_until('postgres', q{
SELECT NOT subenabled OR EXISTS (SELECT FROM markers WHERE id=2)
FROM pg_subscription WHERE subname='sales'}) or die 'waiting for name reuse';
ok($sub->log_contains(qr/relation "orders_id_seq" already exists/, $offset), 'OPS-05.detached@blocked');
is($sub->safe_psql('postgres', 'TABLE orders; TABLE markers'), "1|100\n1", 'OPS-05.detached@atomic');
$sub->safe_psql('postgres', q{
SET pg_ddlsync.allow_subscriber_ddl=on;
ALTER SEQUENCE orders_id_seq OWNED BY orders.id;
ALTER SUBSCRIPTION sales ENABLE});
$pub->wait_for_catchup('sales');
is($sub->safe_psql('postgres', 'TABLE orders; TABLE markers ORDER BY id'), "100\n1\n2", 'OPS-05.detached@retry');
is(report($sub, 'orders'), report($pub, 'orders'), 'OPS-05.detached@aligned');
$_->stop for ($sub, $pub);

# Change one property per sequence. The PG19 sequence worker compares all
# these properties except CACHE. Observe its decisions separately from DML.
my %changes = (
	type => ['AS bigint MAXVALUE 2147483647', 'bigint', 'AS integer'],
	start => ['START 5', '5', 'START 1'],
	increment => ['INCREMENT 3', '3', 'INCREMENT 1'],
	minvalue => ['MINVALUE 0', '0', 'MINVALUE 1'],
	maxvalue => ['MAXVALUE 500', '500', 'NO MAXVALUE'],
	cycle => ['CYCLE', 'true', 'NO CYCLE'],
	cache => ['CACHE 4', '4', 'CACHE 1']);
my @keys = sort keys %changes;
my $setup = join '', map { "CREATE TABLE jobs_$_ (id serial PRIMARY KEY);" } @keys;
$pub = node('source', "$setup CREATE PUBLICATION rows_only FOR ALL TABLES");
$sub = node('target', $setup, config => "wal_retrieve_retry_interval='200ms'");
subscribe($pub, $sub, 'native', 'rows_only');
$pub->safe_psql('postgres', join '', map { "INSERT INTO jobs_$_ DEFAULT VALUES;" } @keys);
$pub->wait_for_catchup('native');
for my $key (@keys)
{
	my $id = "OPS-06.$key";
	my $t = "jobs_$key";
	my $seq = "${t}_id_seq";
	my ($option, $expected) = @{$changes{$key}};
	is($sub->safe_psql('postgres', "TABLE $t; SELECT is_called FROM $seq"), "1\nf", "$id\@rows");
	my $base = report($pub, $t);
	is(report($sub, $t), $base, "$id\@counter");
	$sub->safe_psql('postgres', "ALTER SEQUENCE $seq $option");
	my $other = report($sub, $t);
	like($other, qr/"sequence public\.$seq", "$key", "$expected"/, "$id\@property");
	isnt($other, $base, "$id\@report");
}

$offset = -s $sub->logfile;
$pub->safe_psql('postgres', 'CREATE PUBLICATION seqs FOR ALL SEQUENCES');
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION native ADD PUBLICATION seqs');
$sub->wait_for_log(qr/mismatched or renamed sequences on subscriber/, $offset);
for my $key (@keys)
{
	my $seq = "jobs_${key}_id_seq";
	is($sub->safe_psql('postgres', qq{
SELECT srsubstate = 'r' FROM pg_subscription_rel WHERE srrelid='$seq'::regclass;
SELECT is_called FROM $seq}), $key eq 'cache' ? "t\nt" : "f\nf", "OPS-06.$key\@worker");
	$sub->safe_psql('postgres', "ALTER SEQUENCE $seq $changes{$key}[2]");
}
wait_ready($pub, $sub, 'native');
for my $key (@keys)
{
	my $t = "jobs_$key";
	is(report($sub, $t), report($pub, $t), "OPS-06.$key\@repair");
	is($sub->safe_psql('postgres', "SELECT last_value, is_called FROM ${t}_id_seq"),
		'1|t', "OPS-06.$key\@sync");
}
$_->stop for ($sub, $pub);
done_testing();
