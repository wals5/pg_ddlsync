# Copyright (c) 2026, PostgreSQL Global Development Group

# A publication must never send a stored value to a generated target.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe);

my $register = q{SELECT ddlsync.register_table('invoice')};
my $tax = 'tax int GENERATED ALWAYS AS (price / 10) STORED';
my $stored = q{(publish_generated_columns = 'stored')};
my %changes = (
	option => "ALTER PUBLICATION p_biz SET $stored",
	create => "CREATE PUBLICATION p_extra FOR ALL TABLES WITH $stored",
	add => 'ALTER PUBLICATION p_extra ADD TABLES IN SCHEMA public',
	set => 'ALTER PUBLICATION p_extra SET TABLES IN SCHEMA public');

sub race
{
	my ($case, $change, $first, $end, $action) = @_;
	my $live = $action eq 'column';
	my $name = $change eq 'option' ? 'p_biz' : 'p_extra';
	my $pub = node("pub_$case", 'CREATE PUBLICATION p_biz FOR ALL TABLES');
	my $sub = node("sub_$case");
	subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error = true)');
	$pub->safe_psql('postgres', "CREATE PUBLICATION p_extra WITH $stored")
	  if $change eq 'add' || $change eq 'set';

	my $table_change = $register;
	if ($live)
	{
		$pub->safe_psql('postgres', qq{
CREATE TABLE invoice (id int PRIMARY KEY, price int);
$register;
INSERT INTO invoice VALUES (0, 70)});
		$pub->wait_for_catchup('sales');
		# Also find a stored column after an unrelated subcommand.
		my $prefix = $change eq 'set' ? 'ADD COLUMN qty int DEFAULT 4, ' : '';
		$table_change = "ALTER TABLE invoice ${prefix}ADD COLUMN $tax";
	}
	else
	{
		$pub->safe_psql('postgres', "CREATE TABLE invoice (id int PRIMARY KEY, price int, $tax)");
	}

	my ($one, $two) = ($table_change, $changes{$change});
	($one, $two) = ($two, $one) unless $first eq $action;
	my $holder = $pub->background_psql('postgres');
	my $waiting = $pub->background_psql('postgres', on_error_stop => 0);
	my $holder_pid = $holder->query_safe('SELECT pg_backend_pid()');
	# For implicit membership, take a transaction snapshot before the change.
	$waiting->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ') if $change ne 'option';
	my $waiting_pid = $waiting->query_safe('SELECT pg_backend_pid()');
	$holder->query_safe("BEGIN; $one");
	if ($live && $first eq 'option')
	{
		my $control = $end eq 'commit' ? 'note text'
		  : 'gross int GENERATED ALWAYS AS (price + 1) VIRTUAL';
		my ($rc, undef, $err) = $pub->psql('postgres', qq{
BEGIN;
SET LOCAL lock_timeout = '2s';
ALTER TABLE invoice ADD COLUMN $control;
ROLLBACK});
		is($rc, 0, "$case\@concurrent compatible column can be added before the option commits")
		  or diag $err;
	}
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

	my $table_won = ($first eq $action) == ($end eq 'commit');
	my %original = (option => 'n', create => '', add => 's', set => 's');
	my $state;
	if ($live)
	{
		my $columns = $change eq 'set' ? 'qty:,tax:s' : 'tax:s';
		# Registration plus one ALTER event, even for two added columns.
		$state = $table_won ? "$original{$change}|1|2" : 's|1|1';
		is($pub->safe_psql('postgres', q{
SELECT string_agg(attname || ':' || attgenerated::text, ',' ORDER BY attnum)
FROM pg_attribute WHERE attrelid = 'invoice'::regclass AND attname IN ('tax', 'qty')}),
			$table_won ? $columns : '',
			"$case\@column only a successful ALTER adds the stored tax");
	}
	else
	{
		$state = $table_won ? "$original{$change}|1|1" : 's|0|0';
	}
	is($pub->safe_psql('postgres', qq{
SELECT (SELECT pubgencols FROM pg_publication WHERE pubname = '$name'),
       (SELECT count(*) FROM ddlsync.managed_tables),
       (SELECT count(*) FROM ddlsync.ddl_channel)}), $state,
		"$case\@catalog publication, registration and events agree");
	is($pub->safe_psql('postgres', q{
SELECT count(*) FROM pg_publication_tables WHERE pubname = 'p_extra' AND tablename = 'invoice'}),
		$table_won ? 0 : 1, "$case\@membership only the committed change publishes invoice")
	  if $change ne 'option';

	# If both committed, exercise the broken route instead of repairing it.
	if (!$table_won && ($end eq 'abort' || $result !~ /^\s*00000\s*$/))
	{
		$pub->safe_psql('postgres',
			"ALTER PUBLICATION $name SET (publish_generated_columns = 'none')");
		my ($rc, undef, $err) = $pub->psql('postgres', $table_change);
		is($rc, 0, "$case\@retry retry after restoring local computation") or diag $err;
	}
	$pub->wait_for_catchup('sales');
	$pub->safe_psql('postgres', 'INSERT INTO invoice VALUES (1, 100)');
	$sub->poll_query_until('postgres', q{
SELECT NOT subenabled OR EXISTS (SELECT FROM invoice WHERE id = 1)
FROM pg_subscription WHERE subname = 'sales'}) or die "$case invoice did not arrive";
	my $rows = $live ? "0|70|7\n1|100|10" : '1|100|10';
	$rows = "0|70|4|7\n1|100|4|10" if $change eq 'set';
	is($pub->safe_psql('postgres', 'TABLE invoice ORDER BY id'), $rows,
		"$case\@source publisher computes the invoice tax") if $live;
	is($sub->safe_psql('postgres', 'TABLE invoice ORDER BY id'), $rows,
		"$case\@rows subscriber computes the invoice tax");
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
		race("CON-06.$first-$end", 'option', $first, $end, 'register');
	}
}

for my $first (qw(register publication))
{
	race("CON-07.create-$first", 'create', $first, 'commit', 'register');
	race("CON-07.schema-$first", 'add', $first, 'commit', 'register');
}

for my $first (qw(column option))
{
	for my $end (qw(commit abort))
	{
		race("CON-08.$first-$end", 'option', $first, $end, 'column');
	}
}

for my $change (qw(create add set))
{
	for my $first (qw(column publication))
	{
		race("CON-09.$change-$first", $change, $first, 'commit', 'column');
	}
}

done_testing();
