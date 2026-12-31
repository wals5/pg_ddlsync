# Copyright (c) 2026, PostgreSQL Global Development Group

# Subscription admission must use the state that core is going to alter.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe publication_cutoff wait_for_ddl wait_channel);

my $table = 'CREATE TABLE orders(id int PRIMARY KEY)';
my $setup = "$table; CREATE PUBLICATION p_biz FOR TABLE orders";
my $alter = 'ALTER SUBSCRIPTION sales';
my $state = q{
SELECT substream, subpublications,
  coalesce((SELECT srsubstate FROM pg_subscription_rel
            WHERE srsubid=s.oid AND srrelid='ddlsync.ddl_channel'::regclass), '-'),
  (SELECT srsubstate FROM pg_subscription_rel
   WHERE srsubid=s.oid AND srrelid='orders'::regclass)
FROM pg_subscription s WHERE subname='sales'};
my $status = q{\echo :SQLSTATE :LAST_ERROR_MESSAGE};

# A native subscription can change streaming while attachment waits. Keep a
# historical registration on another route to exercise the retry's refresh.
for my $op (qw(add set))
{
	for my $mode (qw(on parallel))
	{
		my $id = "CON-23.$op-$mode";
		my $pub = node("pub_$op$mode", qq{
$setup;
CREATE TABLE history(id int PRIMARY KEY);
CREATE PUBLICATION archive FOR TABLE history;
SET pg_ddlsync.require_ready_slot=off;
SELECT ddlsync.register_table('history')});
		my $sub = node("sub_$op$mode", $table);
		subscribe($pub, $sub, 'sales', 'p_biz', 'WITH (streaming=off)');
		my $cutoff = publication_cutoff($pub, $sub, 'sales', 'INSERT INTO orders VALUES (1)');
		my $pubs = $op eq 'add' ? 'p_ddl' : 'p_biz, p_ddl';
		my $attach = "$alter $op PUBLICATION $pubs WITH (ddlsync_cutoff='$cutoff')";
		my $holder = $sub->background_psql('postgres');
		my $pid = $holder->query_safe(qq{
BEGIN;
CREATE PUBLICATION onward FOR ALL TABLES;
$alter SET (streaming=$mode);
SELECT pg_backend_pid()});
		my $waiting = $sub->background_psql('postgres', on_error_stop => 0);
		wait_for_ddl($sub, $waiting, $id, $attach, $pid);
		$holder->query_safe('COMMIT');
		like(scalar $waiting->query($status), qr/0A000 .*streaming.*off/, "$id\@error");
		$_->quit for ($holder, $waiting);

		my $stream = $mode eq 'on' ? 't' : 'p';
		my $actual = $sub->safe_psql('postgres', $state);
		is($actual, "$stream|{p_biz}|-|r", "$id\@unchanged");
		$sub->safe_psql('postgres', "$alter SET (streaming=off)");
		# Avoid a duplicate ADD if the first attachment wrongly committed.
		$sub->safe_psql('postgres', $attach) unless $actual =~ /p_ddl/;
		wait_channel($pub, $sub, 'sales');
		is($sub->safe_psql('postgres', $state), 'f|{p_biz,p_ddl}|r|r', "$id\@ready");
		is($sub->safe_psql('postgres', q{
SELECT to_regclass('history') IS NULL, count(*) FROM ddlsync.managed_tables}),
			't|0', "$id\@history");
		$pub->safe_psql('postgres', q{
SELECT ddlsync.register_table('orders');
ALTER TABLE orders ADD COLUMN amount int DEFAULT 42;
INSERT INTO orders VALUES (2,70)});
		$pub->wait_for_catchup('sales');
		is($sub->safe_psql('postgres', 'TABLE orders ORDER BY id'), "1|42\n2|70", "$id\@rows");
		$_->stop for ($sub, $pub);
	}
}

# Hold the first ALTER between the hook and core's lookup. The unchanged
# SET is legal only if the channel still belongs to sales when it runs.
for my $case (qw(set-first drop-first))
{
	my $id = "CON-24.$case";
	my $pub = node("pub_$case", $setup);
	my $sub = node("sub_$case", $table);
	subscribe($pub, $sub, 'sales', 'p_biz, p_ddl');
	my $cutoff = publication_cutoff($pub, $sub, 'sales', 'INSERT INTO orders VALUES (1)');
	my $set = "$alter SET PUBLICATION p_biz, p_ddl WITH (refresh=false)";
	my $drop = "$alter DROP PUBLICATION p_ddl WITH (ddlsync_cutoff='$cutoff')";
	# With no refresh this SET cannot attach. It needs the subscription
	# lock only, even when another session is changing a publication.
	if ($case eq 'set-first')
	{
		is($sub->safe_psql('postgres', qq{
BEGIN;
$set;
SELECT count(*) FROM pg_locks WHERE pid=pg_backend_pid()
 AND relation='ddlsync.ddl_channel'::regclass AND mode='ShareUpdateExclusiveLock';
ROLLBACK}), '0', "$id\@channel-lock");
	}
	my ($one, $two) = $case eq 'set-first' ? ($set, $drop) : ($drop, $set);
	$sub->safe_psql('postgres', q{
CREATE FUNCTION pause_sales() RETURNS event_trigger LANGUAGE plpgsql AS $$
BEGIN
    IF current_setting('application_name') = 'first_alter' THEN
        PERFORM pg_advisory_xact_lock(104);
    END IF;
END;
$$;
CREATE EVENT TRIGGER pause_sales ON ddl_command_start
    WHEN TAG IN ('ALTER SUBSCRIPTION') EXECUTE FUNCTION pause_sales()});
	my $gate = $sub->background_psql('postgres');
	my $holder = $sub->background_psql('postgres', on_error_stop => 0);
	my $waiting = $sub->background_psql('postgres', on_error_stop => 0);
	my $lock = $gate->query_safe('BEGIN; SELECT pg_advisory_xact_lock(104); SELECT pg_backend_pid()');
	my $pid = $holder->query_safe("SET application_name='first_alter'; SELECT pg_backend_pid()");
	$holder->query_until(qr/starting/, "\\echo starting\n$one;\n");
	my $blocked = "$lock = ANY(pg_blocking_pids($pid))";
	$sub->poll_query_until('postgres', qq{
SELECT $blocked OR (state LIKE 'idle%' AND query LIKE 'ALTER SUBSCRIPTION%')
FROM pg_stat_activity WHERE pid=$pid}) or die "$id first ALTER stalled";
	is($sub->safe_psql('postgres', "SELECT $blocked"), 't', "$id\@fence");
	wait_for_ddl($sub, $waiting, $id, $two, $pid);
	$gate->query_safe('COMMIT');
	like(scalar $holder->query($status), qr/^\s*00000\s*$/, "$id\@first");
	like(scalar $waiting->query($status),
		$case eq 'set-first' ? qr/^\s*00000\s*$/ : qr/0A000 .*refresh.*false/, "$id\@second");
	$_->quit for ($gate, $holder, $waiting);
	is($sub->safe_psql('postgres', $state), 'f|{p_biz}|-|r', "$id\@detached");
	$pub->safe_psql('postgres', 'INSERT INTO orders VALUES (2)');
	$pub->wait_for_catchup('sales');
	is($sub->safe_psql('postgres', 'TABLE orders ORDER BY id'), "1\n2", "$id\@rows");
	$_->stop for ($sub, $pub);
}
done_testing();
