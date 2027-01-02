# Copyright (c) 2026, PostgreSQL Global Development Group

# A stored expression can name an index on this table or an unmanaged table.
# A concurrent rebuild replaces the index under the same name with a new OID.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $setup = q{
CREATE SCHEMA warehouse;
CREATE TABLE warehouse.stock(id int PRIMARY KEY, qty int);
CREATE UNIQUE INDEX stock_qty ON warehouse.stock(qty)};
my $pub = node('pub', "$setup; CREATE PUBLICATION p_biz FOR ALL TABLES");
my $sub = node('sub', $setup);
sub source { $pub->safe_psql('postgres', shift); }
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');
source(q{
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments');
CREATE TABLE orders(id int PRIMARY KEY, qty int, own regclass, other_ref regclass);
CREATE UNIQUE INDEX target ON orders(qty);
CREATE UNIQUE INDEX spare ON orders(id,qty);
SELECT ddlsync.register_table('orders');
ALTER TABLE orders
    ADD hit bool GENERATED ALWAYS AS (own = 'target'::regclass) STORED,
    ADD other_hit bool GENERATED ALWAYS AS (other_ref = 'warehouse.stock_qty'::regclass) STORED;
INSERT INTO orders VALUES (1,10,'target','warehouse.stock_qty');
INSERT INTO payments VALUES (1)});
check_payment($sub, 'sales', 1, 'REF-25.local@setup');
my $read = 'SELECT id,own,hit,other_ref,other_hit FROM orders ORDER BY id';
my $first = '1|target|t|warehouse.stock_qty|t';
my $refs = q{SELECT 'target'::regclass::oid, 'warehouse.stock_qty'::regclass::oid};
my $spare = q{SELECT 'spare'::regclass::oid};
my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
my $count = source($events);
my $local = source($refs);
my $peer = $sub->safe_psql('postgres', "$refs; $spare");
is(source($read), $first, 'REF-25.local@before-pub');
is($sub->safe_psql('postgres', $read), $first, 'REF-25.local@before-sub');

# Plain REINDEX changes the physical file but preserves the identity. An
# unreferenced index on the same managed table can still be replaced.
my $file = q{SELECT pg_relation_filenode('target')};
my $before = source($file);
source('REINDEX INDEX target');
isnt(source($file), $before, 'REF-25.local@rebuilt');
is(source($refs), $local, 'REF-25.local@plain');
my $original = source($spare);
source('REINDEX INDEX CONCURRENTLY spare');
isnt(source($spare), $original, 'REF-25.local@spare');
is(source($refs), $local, 'REF-25.local@preserved');
is(source($events), $count, 'REF-25.local@events');

for my $spec (
	['same-index', 'INDEX CONCURRENTLY target'],
	['trailing', '(CONCURRENTLY false) INDEX CONCURRENTLY target'],
	['same-table', 'TABLE CONCURRENTLY orders'],
	['other-index', 'INDEX CONCURRENTLY warehouse.stock_qty'],
	['other-table', '(CONCURRENTLY) TABLE warehouse.stock'],
	['schema', 'SCHEMA CONCURRENTLY warehouse'],
	['database', 'DATABASE CONCURRENTLY postgres'])
{
	my ($key, $action) = @$spec;
	my $id = "REF-24.$key";
	my $sql = "REINDEX $action";
	my $old = source($refs);
	my ($rc, undef, $err) = $pub->psql('postgres', "\\set VERBOSITY verbose\n$sql");
	ok($rc && $err =~ /0A000:.*REINDEX/i, "$id\@error") or diag($err || "accepted $sql");
	like($err, qr/HINT:.*REINDEX without CONCURRENTLY/i, "$id\@hint");
	is(source($refs), $old, "$id\@oids");
	is(source($events), $count, "$id\@events");
}

# Like PostgreSQL, use the last CONCURRENTLY setting in the option list.
$before = source($file);
source('REINDEX (CONCURRENTLY true, CONCURRENTLY false) INDEX target');
isnt(source($file), $before, 'REF-25.local@last-false-rebuilt');
is(source($refs), $local, 'REF-25.local@last-false-oids');

source(q{
INSERT INTO orders VALUES (2,11,'target','warehouse.stock_qty');
INSERT INTO payments VALUES (2)});
check_payment($sub, 'sales', 2, 'REF-25.local@applied');
my $want = "$first\n2|target|t|warehouse.stock_qty|t";
is(source($read), $want, 'REF-25.local@rows-pub');
is($sub->safe_psql('postgres', $read), $want, 'REF-25.local@rows-sub');
is($sub->safe_psql('postgres', "$refs; $spare"), $peer, 'REF-25.local@peer');
$sub->stop;
$pub->stop;
done_testing();
