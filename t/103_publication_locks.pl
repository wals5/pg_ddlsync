# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node);

my $pub = node('pub');
sub sql { return $pub->safe_psql('postgres', shift); }

# Wait for a lock or an early finish. Neither session can start the next
# command until the caller has checked its result.
sub start_waiter
{
	my ($id, $ddl) = @_;
	my $s = $pub->background_psql('postgres', on_error_stop => 0);
	my $pid = $s->query_safe('SELECT pg_backend_pid()');
	$s->query_until(qr/starting/, "\\echo starting\n/* $id */ $ddl;\n");
	my $blocked = "cardinality(pg_blocking_pids($pid)) > 0";
	$pub->poll_query_until('postgres', qq{
SELECT $blocked OR (state LIKE 'idle%' AND query LIKE '/* $id */%')
FROM pg_stat_activity WHERE pid=$pid}) or die "$id did not start";
	is(sql("SELECT $blocked"), 't', "$id\@wait");
	return $s;
}

sub finish_waiter
{
	my ($id, $s) = @_;
	my $result = $s->query(q{\echo :SQLSTATE :LAST_ERROR_MESSAGE});
	like($result, qr/^\s*00000\s*$/, "$id\@commit");
	$s->quit;
}

# Stop both commands before PG locks the automatically excluded tables.
my $holder = $pub->background_psql('postgres', on_error_stop => 0);
$holder->query_safe('BEGIN; LOCK TABLE ddlsync.ddl_channel IN SHARE UPDATE EXCLUSIVE MODE');
my @names = qw(firstpub secondpub);
my @wait = map { start_waiter("CON-16.$_", "CREATE PUBLICATION $_ FOR ALL TABLES") } @names;
$holder->query_safe('COMMIT');
for my $name (@names)
{
	finish_waiter("CON-16.$name", shift @wait);
	is(sql(qq{
SELECT count(*) FROM pg_publication_rel pr JOIN pg_publication p ON p.oid=pr.prpubid
WHERE p.pubname='$name' AND p.puballtables AND pr.prrelid IN
('ddlsync.ddl_channel'::regclass,'ddlsync.managed_tables'::regclass)}),
		2, "CON-16.$name\@exclusions");
}

# A publisher changing membership or options can wait for a table
# that is itself going away. DROP must still be able to remove its row.
sql(q{
DROP PUBLICATION firstpub, secondpub;
CREATE PUBLICATION p FOR ALL TABLES WITH (publish='insert');
CREATE TABLE added(id int PRIMARY KEY);
CREATE TABLE extra(id int PRIMARY KEY);
SET pg_ddlsync.require_ready_slot=off;
SELECT ddlsync.register_table('added')});
for my $op (qw(option membership))
{
	my $id = "CON-17.$op";
	sql(q{
CREATE TABLE orders(id int PRIMARY KEY, qty int);
SET pg_ddlsync.require_ready_slot=off;
SELECT ddlsync.register_table('orders')});
	$holder->query_safe('BEGIN; ALTER TABLE orders ALTER qty SET DEFAULT 1');
	my $sql = $op eq 'option' ? "SET (publish='insert,update')" : 'SET ALL TABLES';
	my $waiting = start_waiter($id, "ALTER PUBLICATION p $sql");
	$holder->query('DROP TABLE orders');
	my $status = $holder->query(q{\echo :SQLSTATE :LAST_ERROR_MESSAGE});
	$holder->query('COMMIT');
	like($status, qr/^00000\s*$/, "$id\@drop");
	finish_waiter($id, $waiting);
	is(sql(q{SELECT pubupdate, to_regclass('orders') IS NULL,
  (SELECT count(*) FROM ddlsync.managed_tables) FROM pg_publication WHERE pubname='p'}),
		't|t|1', "$id\@catalog");
}

sql(q{CREATE PUBLICATION single FOR TABLE added});
$holder->query_safe('BEGIN; ALTER TABLE added ADD COLUMN note text');
my ($rc, undef, $err) = $pub->psql('postgres',
	"SET lock_timeout='1s'; ALTER PUBLICATION single ADD TABLE extra");
is($rc, 0, 'CON-18.explicit@add') or diag $err;
$holder->query_safe('ROLLBACK');
is(sql(q{SELECT string_agg(tablename,',' ORDER BY tablename) FROM pg_publication_tables
WHERE pubname='single'}), 'added,extra', 'CON-18.explicit@members');
$holder->query_safe('BEGIN; ALTER TABLE added ADD COLUMN note text');
($rc, undef, $err) = $pub->psql('postgres',
	"SET lock_timeout='1s'; ALTER PUBLICATION single DROP TABLE extra");
is($rc, 0, 'CON-18.explicit@drop') or diag $err;
$holder->query_safe('ROLLBACK');
is(sql(q{SELECT tablename FROM pg_publication_tables WHERE pubname='single'}),
	'added', 'CON-18.explicit@retained');

# Two independent enrollments used to take compatible locks at CREATE
# and then deadlock when both tried to register in the same transaction.
sql(q{
CREATE SCHEMA east;
CREATE SCHEMA west;
CREATE TABLE east.orders(id int PRIMARY KEY);
CREATE TABLE west.orders(id int PRIMARY KEY)});
$holder->query_safe(q{
BEGIN;
SET LOCAL pg_ddlsync.require_ready_slot=off;
CREATE PUBLICATION p_east FOR TABLES IN SCHEMA east});
my $other = start_waiter('CON-20.schema', q{BEGIN;
SET LOCAL pg_ddlsync.require_ready_slot=off;
CREATE PUBLICATION p_west FOR TABLES IN SCHEMA west;
SELECT ddlsync.register_table('west.orders');
COMMIT});
$holder->query(q{SELECT ddlsync.register_table('east.orders')});
my $status = $holder->query(q{\echo :SQLSTATE :LAST_ERROR_MESSAGE});
$holder->query('COMMIT');
like($status, qr/^00000\s*$/, 'CON-20.schema@register');
finish_waiter('CON-20.schema', $other);
is(sql(q{SELECT p.pubname, m.relid FROM pg_publication_tables p
JOIN ddlsync.managed_tables m ON m.relid=to_regclass(p.schemaname||'.'||p.tablename)
WHERE p.pubname IN ('p_east','p_west') ORDER BY 1}),
	"p_east|east.orders\np_west|west.orders", 'CON-20.schema@members');
$holder->quit;
$pub->stop;
done_testing();
