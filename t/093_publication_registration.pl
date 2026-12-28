# Copyright (c) 2026, PostgreSQL Global Development Group

# A publication must never send a stored value to a generated target.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $register = q{SELECT ddlsync.register_table('invoice')};
my $stored = q{(publish_generated_columns = 'stored')};
my %changes = (
	option => "ALTER PUBLICATION p_biz SET $stored",
	create => "CREATE PUBLICATION p_extra FOR ALL TABLES WITH $stored",
	schema => 'ALTER PUBLICATION p_extra ADD TABLES IN SCHEMA public');

sub race
{
	my ($case, $change, $first, $end) = @_;
	my $name = $change eq 'option' ? 'p_biz' : 'p_extra';
	my $pub = node("pub_$case", 'CREATE PUBLICATION p_biz FOR ALL TABLES');
	my $sub = node("sub_$case");
	subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error = true)');
	$pub->safe_psql('postgres', "CREATE PUBLICATION p_extra WITH $stored")
	  if $change eq 'schema';
	$pub->safe_psql('postgres', q{
CREATE TABLE invoice (id int PRIMARY KEY, price int,
    tax int GENERATED ALWAYS AS (price / 10) STORED)});

	my ($one, $two) = ($register, $changes{$change});
	($one, $two) = ($two, $one) unless $first eq 'register';
	my $holder = $pub->background_psql('postgres');
	my $waiting = $pub->background_psql('postgres', on_error_stop => 0);
	my $holder_pid = $holder->query_safe('SELECT pg_backend_pid()');
	# For implicit membership, take a transaction snapshot before the change.
	$waiting->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ') if $change ne 'option';
	my $waiting_pid = $waiting->query_safe('SELECT pg_backend_pid()');
	$holder->query_safe("BEGIN; $one");
	$waiting->query_until(qr/starting/, "\\echo starting\n/* $case */ $two;\n");

	# An early completion is a failure too. Observe it without waiting for a timeout.
	my $blocked = "$holder_pid = ANY(pg_blocking_pids($waiting_pid))";
	$pub->poll_query_until('postgres', qq{
SELECT $blocked OR (state LIKE 'idle%' AND query LIKE '/* $case */%')
FROM pg_stat_activity WHERE pid = $waiting_pid}) or die "$case second command stalled";
	is($pub->safe_psql('postgres', "SELECT $blocked"), 't',
		"$case\@wait second command waits for the first transaction");
	$holder->query_safe($end);
	my $result = $waiting->query(q{\echo :SQLSTATE :LAST_ERROR_MESSAGE});
	like($result, $end eq 'commit' ? qr/0A000 .*$name.*public\.invoice.*tax/ : qr/^\s*00000\s*$/,
		"$case\@result reject the conflict after commit or proceed after rollback");
	$waiting->query('COMMIT') if $change ne 'option';
	$waiting->quit;
	$holder->quit;

	my $managed = ($first eq 'register') == ($end eq 'commit');
	my %original = (option => 'n', create => '', schema => 's');
	is($pub->safe_psql('postgres', qq{
SELECT (SELECT pubgencols FROM pg_publication WHERE pubname = '$name'),
       (SELECT count(*) FROM ddlsync.managed_tables),
       (SELECT count(*) FROM ddlsync.ddl_channel)}), $managed ? "$original{$change}|1|1" : 's|0|0',
		"$case\@catalog publication, registration and event agree");
	is($pub->safe_psql('postgres', q{
SELECT count(*) FROM pg_publication_tables WHERE pubname = 'p_extra' AND tablename = 'invoice'}),
		$managed ? 0 : 1, "$case\@membership only the committed change publishes invoice")
	  if $change ne 'option';

	unless ($managed)
	{
		$pub->safe_psql('postgres',
			"ALTER PUBLICATION $name SET (publish_generated_columns = 'none')");
		my ($rc, undef, $err) = $pub->psql('postgres', $register);
		is($rc, 0, "$case\@retry register after restoring local computation") or diag $err;
	}
	$pub->wait_for_catchup('sales');
	$pub->safe_psql('postgres', 'INSERT INTO invoice VALUES (1, 100)');
	$sub->poll_query_until('postgres', q{
SELECT NOT subenabled OR EXISTS (SELECT FROM invoice)
FROM pg_subscription WHERE subname = 'sales'}) or die "$case invoice did not arrive";
	is($sub->safe_psql('postgres', 'TABLE invoice'), '1|100|10',
		"$case\@rows subscriber computes the first invoice tax");
	is($sub->safe_psql('postgres', q{
SELECT subenabled, apply_error_count FROM pg_subscription s
JOIN pg_stat_subscription_stats e ON e.subid = s.oid WHERE s.subname = 'sales'}), 't|0',
		"$case\@subscription subscription stays enabled without apply errors");
	$sub->stop;
	$pub->stop;
}

for my $first (qw(register option))
{
	for my $end (qw(commit abort))
	{
		race("CON-06.$first-$end", 'option', $first, $end);
	}
}

for my $change (qw(create schema))
{
	for my $first (qw(register publication))
	{
		race("CON-07.$change-$first", $change, $first, 'commit');
	}
}

done_testing();
