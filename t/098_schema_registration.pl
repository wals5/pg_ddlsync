# Copyright (c) 2026, PostgreSQL Global Development Group

# Schema renames and table registration must agree on the qualified name.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Utils qw(slurp_file);
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error = true)');
$pub->safe_psql('postgres', q{
CREATE SCHEMA other;
CREATE TABLE payments (id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')});

my $id = 0;

sub race
{
	my ($case, $first, $end, $source) = @_;
	my $replay = $first ne 'register' && $first ne 'rename';
	my $conflict = $first eq 'conflict';
	$id++;
	my ($old, $new) = ("shop$id", "store$id");
	$source //= $old;
	my $create = "CREATE SCHEMA $old; CREATE TABLE $old.local_only (id int);
CREATE TABLE $source.orders (id int PRIMARY KEY)";
	my $register = "SELECT ddlsync.register_table('$source.orders')";
	my $rename = "ALTER SCHEMA $old RENAME TO $new";
	my $moved = "$new.orders";
	if ($first eq 'move')
	{
		$rename = "CREATE SCHEMA $new; ALTER TABLE $old.orders SET SCHEMA $new";
	}
	elsif ($first eq 'table' || $conflict)
	{
		$moved = "$old.archived";
		$rename = "ALTER TABLE $old.orders RENAME TO archived";
	}
	my $free_key = "ALTER TABLE $moved RENAME CONSTRAINT orders_pkey TO archived_pkey";
	$rename .= "; $free_key" if $first eq 'table';
	my $registry = qq{SELECT relid FROM ddlsync.managed_tables
WHERE relid IN (to_regclass('$old.orders'), to_regclass('$moved'))};
	my $done = "EXISTS ($registry) OR NOT subenabled FROM pg_subscription WHERE subname = 'sales'";
	my $events = qq{SELECT schema_name FROM ddlsync.ddl_channel
WHERE op_type = 'register_table' AND table_name = 'orders' AND schema_name IN ('$old', '$new')};

	$pub->safe_psql('postgres', $create);
	my $original;
	my $offset = -s $sub->logfile;
	if ($replay)
	{
		$sub->safe_psql('postgres', $create);
		$original = $sub->safe_psql('postgres', "SELECT '$old.orders'::regclass::oid");
	}
	my $node = $replay ? $sub : $pub;
	my $holder = $node->background_psql('postgres');
	my $pid = $holder->query_safe('SELECT pg_backend_pid()');
	my ($one, $two) = $first eq 'register' ? ($register, $rename) : ($rename, $register);
	if ($source ne $old)
	{
		# Move the table while registration waits. The rename must conflict
		# in the destination schema and the source must become available.
		my $move = $pub->background_psql('postgres');
		my $move_pid = $move->query_safe(qq{
BEGIN;
ALTER TABLE $source.orders SET SCHEMA $old;
SELECT pg_backend_pid()});
		$holder->query_until(qr/starting/, "\\echo starting\nBEGIN; $one;\n");
		ok($pub->poll_query_until('postgres', "SELECT $move_pid = ANY(pg_blocking_pids($pid))"),
			"$case\@move registration waits for SET SCHEMA") or die 'registration did not wait';
		$move->query_safe('COMMIT');
		$move->quit;
		$holder->query_safe('SELECT 1');
	}
	else
	{
		$holder->query_safe("BEGIN; $one");
	}

	if ($replay)
	{
		# B has an empty, unmapped table. After waiting for a rename,
		# apply must decide again whether that qualified name exists.
		$pub->safe_psql('postgres', $register);
		my $blocked = qq{SELECT EXISTS (SELECT FROM pg_stat_subscription
WHERE subname = 'sales' AND $pid = ANY(pg_blocking_pids(pid)))};
		$sub->poll_query_until('postgres', "SELECT ($blocked) OR $done")
		  or die "$case no outcome for incoming registration";
		is($sub->safe_psql('postgres', $blocked), 't', "$case\@wait");
		$holder->query_safe($end);
	}
	else
	{
		my $waiting = $pub->background_psql('postgres', on_error_stop => 0);
		$waiting->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
		my $waitpid = $waiting->query_safe('SELECT pg_backend_pid()');
		$waiting->query_until(qr/starting/, "\\echo starting\n/* $case */ $two;\n");
		my $blocked = "$pid = ANY(pg_blocking_pids($waitpid))";
		$pub->poll_query_until('postgres', qq{
SELECT $blocked OR (state LIKE 'idle%' AND query LIKE '/* $case */%')
FROM pg_stat_activity WHERE pid = $waitpid}) or die "$case second command stalled";
		is($pub->safe_psql('postgres', "SELECT $blocked"), 't', "$case\@wait");

		my ($rc, undef, $err) = $pub->psql('postgres', q{
BEGIN;
SET LOCAL lock_timeout = '2s';
ALTER SCHEMA other RENAME TO spare;
ROLLBACK});
		is($rc, 0, "$case\@concurrent an unrelated schema can be renamed") or diag $err;
		$holder->query_safe($end);
		my $result = $waiting->query(q{\echo :SQLSTATE :LAST_ERROR_MESSAGE});
		my $reject = $first eq 'register' && $end eq 'commit';
		like($result, $reject ? qr/0A000 .*$old\.orders/ : qr/^\s*00000\s*$/, "$case\@result");
		$waiting->query('COMMIT');
		$waiting->quit;
	}
	$holder->quit;

	if ($first eq 'register' && $end eq 'abort')
	{
		is($pub->safe_psql('postgres', "$events; $registry"), '', "$case\@rollback");
		$pub->safe_psql('postgres', "SELECT ddlsync.register_table('$new.orders')");
	}
	my $schema = $old;
	$schema = $new if ($first eq 'rename' && $end eq 'commit')
	  || ($first eq 'register' && $end eq 'abort');
	$sub->poll_query_until('postgres', "SELECT $done") or die "$case registration did not arrive";
	if ($conflict)
	{
		# Renaming the table alone leaves the primary key index in the way.
		is($sub->safe_psql('postgres', q{SELECT subenabled FROM pg_subscription WHERE subname='sales'}),
			'f', "$case\@blocked");
		like(slurp_file($sub->logfile, $offset), qr/relation "orders_pkey" already exists/,
			"$case\@reason");
		is($sub->safe_psql('postgres', qq{
SELECT to_regclass('$old.orders') IS NULL, EXISTS ($registry),
       EXISTS (SELECT FROM pg_subscription_rel WHERE srrelid = '$moved'::regclass)}),
			't|f|f', "$case\@atomic no new table or registration and no mapping for the archive");
		$sub->safe_psql('postgres', $free_key);
		$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales ENABLE');
		$sub->poll_query_until('postgres', "SELECT $done") or die "$case retry did not finish";
	}
	is($pub->safe_psql('postgres', $events), $schema, "$case\@event one registration with the final name");
	is($pub->safe_psql('postgres', $registry), "$schema.orders", "$case\@publisher");
	is($sub->safe_psql('postgres', $registry), "$schema.orders", "$case\@subscriber");

	if ($replay)
	{
		my $target = $end eq 'commit' ? $moved : "$old.orders";
		is($sub->safe_psql('postgres', "SELECT '$target'::regclass::oid"),
			$original, "$case\@identity original table survives");
	}

	$pub->safe_psql('postgres', qq{
BEGIN;
ALTER TABLE $schema.orders ADD qty int;
INSERT INTO $schema.orders VALUES (7, 3);
COMMIT;
INSERT INTO payments VALUES ($id)});
	check_payment($sub, 'sales', $id, "$case\@progress");
	is($sub->safe_psql('postgres', "SELECT id, qty FROM $schema.orders"), '7|3', "$case\@rows");
	is($sub->safe_psql('postgres', qq{
SELECT (SELECT count(*) FROM $moved), string_agg(attname, ',' ORDER BY attnum)
FROM pg_attribute WHERE attrelid = '$moved'::regclass AND attnum > 0 AND NOT attisdropped}),
		'0|id', "$case\@untouched original table stays local") if $replay && $end eq 'commit';
}

for my $end (qw(commit abort))
{
	race("CON-11.register-$end", 'register', $end);
	race("CON-11.rename-$end", 'rename', $end);
	race("CON-12.$end", 'schema', $end);
	race("CON-13.move-$end", 'move', $end);
	race("CON-13.rename-$end", 'table', $end);
}
race('CON-11.move', 'register', 'commit', 'other');
race('CON-14.base', 'conflict', 'commit');
$sub->stop;
$pub->stop;
done_testing();
