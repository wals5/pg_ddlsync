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
	like($result, qr/^00000\s*$/, "$id\@commit");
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
$holder->quit;
$pub->stop;
done_testing();
