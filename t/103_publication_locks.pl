# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node wait_for_ddl);

my $pub = node('pub');
sub sql { return $pub->safe_psql('postgres', shift); }

sub start_waiter
{
	my ($id, $ddl, $holder) = @_;
	my $s = $pub->background_psql('postgres', on_error_stop => 0);
	wait_for_ddl($pub, $s, $id, $ddl, $holder);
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
my $pid = $holder->query_safe('SELECT pg_backend_pid()');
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
	my $waiting = start_waiter($id, "ALTER PUBLICATION p $sql", $pid);
	$holder->query('DROP TABLE orders');
	my $status = $holder->query(q{\echo :SQLSTATE :LAST_ERROR_MESSAGE});
	$holder->query('COMMIT');
	like($status, qr/^00000\s*$/, "$id\@drop");
	finish_waiter($id, $waiting);
	is(sql(q{SELECT pubupdate, to_regclass('orders') IS NULL,
  (SELECT count(*) FROM ddlsync.managed_tables) FROM pg_publication WHERE pubname='p'}),
		't|t|1', "$id\@catalog");
}

# The same command must wait on its target and leave retained members alone.
sql(q{CREATE PUBLICATION single FOR TABLE added});
for my $locked (qw(retained target))
{
	my $table = $locked eq 'target' ? 'extra' : 'added';
	for my $op (qw(add drop))
	{
		my $id = "CON-18.$op-$locked";
		my $ddl = "ALTER PUBLICATION single $op TABLE extra";
		$holder->query_safe("BEGIN; ALTER TABLE $table ADD COLUMN note text");
		if ($locked eq 'target')
		{
			my $waiting = start_waiter($id, $ddl, $pid);
			$holder->query_safe('ROLLBACK');
			like(scalar $waiting->query(q{\echo :SQLSTATE}), qr/^\s*00000\s*$/, "$id\@result");
			$waiting->quit;
		}
		else
		{
			my ($rc, undef, $err) = $pub->psql('postgres', "SET lock_timeout='1s'; $ddl");
			is($rc, 0, "$id\@result") or diag $err;
			$holder->query_safe('ROLLBACK');
		}
		is(sql(q{SELECT string_agg(tablename,',' ORDER BY tablename) FROM pg_publication_tables
WHERE pubname='single'}), $op eq 'add' ? 'added,extra' : 'added', "$id\@members");
	}
}

# A second statement in each transaction used to upgrade a compatible lock.
for my $op (qw(schema add))
{
	my $id = "CON-20.$op";
	my ($east, $west) = ("east_$op", "west_$op");
	my @commands;
	for my $schema ($east, $west)
	{
		sql("CREATE SCHEMA $schema; CREATE TABLE $schema.orders(id int PRIMARY KEY)");
		sql("CREATE PUBLICATION p_$schema") if $op eq 'add';
		my $ddl = $op eq 'add' ? "ALTER PUBLICATION p_$schema ADD" : "CREATE PUBLICATION p_$schema FOR";
		push @commands, "$ddl TABLES IN SCHEMA $schema";
	}
	$holder->query_safe("BEGIN; SET LOCAL pg_ddlsync.require_ready_slot=off; $commands[0]");
	# psql's \; sends the two statements together in one implicit transaction.
	# An error in either statement must remain visible in SQLSTATE.
	my $other = $pub->background_psql('postgres', on_error_stop => 0);
	$other->query_safe('SET pg_ddlsync.require_ready_slot=off');
	wait_for_ddl($pub, $other, $id,
		"$commands[1] \\; SELECT ddlsync.register_table('$west.orders')", $pid);
	$holder->query("SELECT ddlsync.register_table('$east.orders')");
	my $status = $holder->query(q{\echo :SQLSTATE :LAST_ERROR_MESSAGE});
	$holder->query('COMMIT');
	like($status, qr/^00000\s*$/, "$id\@register");
	finish_waiter($id, $other);
	is(sql(qq{SELECT p.pubname, m.relid FROM pg_publication_tables p
JOIN ddlsync.managed_tables m ON m.relid=to_regclass(p.schemaname||'.'||p.tablename)
WHERE p.pubname IN ('p_$east','p_$west') ORDER BY 1}),
		"p_$east|$east.orders\np_$west|$west.orders", "$id\@members");
}
$holder->quit;
$pub->stop;
done_testing();
