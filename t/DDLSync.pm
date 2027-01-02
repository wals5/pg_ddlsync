# Copyright (c) 2026, PostgreSQL Global Development Group

package t::DDLSync;
use strict;
use warnings FATAL => 'all';
use Exporter 'import';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More ();
use Time::HiRes qw(time usleep);

our @EXPORT_OK = qw(node durable_node subscribe wait_ready wait_channel publication_cutoff wait_apply_lock
  wait_for_ddl wait_payment check_payment failover_standby);

sub node
{
	my ($name, $sql, %options) = @_;
	my $config = delete $options{config} // '';
	my $node = PostgreSQL::Test::Cluster->new($name);
	$node->init(allows_streaming => 'logical', %options);
	$node->append_conf('postgresql.conf',
		"shared_preload_libraries = 'pg_ddlsync'\n$config");
	$node->start;
	$node->safe_psql('postgres', 'CREATE EXTENSION pg_ddlsync');
	$node->safe_psql('postgres', $sql) if defined $sql;
	return $node;
}

# The TAP harness disables fsync. Exercise immediate stops with durable WAL.
sub durable_node
{
	my ($name, $sql, %options) = @_;
	$options{config} = q{
fsync = on
full_page_writes = on
synchronous_commit = on
wal_retrieve_retry_interval = '200ms'
} . ($options{config} // '');
	return node($name, $sql, %options);
}

# Build the physical link before starting logical writers. Some tests
# deliberately delay slot synchronization until after enrollment.
sub failover_standby
{
	my ($pub, $sync) = @_;
	my $standby = PostgreSQL::Test::Cluster->new('standby');
	$pub->backup('base');
	$standby->init_from_backup($pub, 'base', has_streaming => 1);
	my $conn = $pub->connstr . ' dbname=postgres';
	$standby->append_conf('postgresql.conf', qq{
hot_standby_feedback = on
sync_replication_slots = $sync
primary_slot_name = 'physical'
primary_conninfo = '$conn'
});
	$pub->safe_psql('postgres', "SELECT pg_create_physical_replication_slot('physical')");
	$standby->start;
	# Keep the standby ahead of the logical subscriber. Suppress unrelated
	# transaction IDs while synchronizing the first slot snapshot.
	$pub->append_conf('postgresql.conf', q{
synchronized_standby_slots = 'physical'
autovacuum = off
});
	$pub->reload;
	$pub->poll_query_until('postgres',
		"SELECT current_setting('synchronized_standby_slots') = 'physical'")
	  or die 'physical slot not configured';
	return $standby;
}

sub subscribe
{
	my ($pub, $sub, $name, $pubs, $options) = @_;
	$pubs //= 'p_ddl, p_biz';
	$options //= '';
	my $conn = $pub->connstr . ' dbname=postgres';
	$sub->safe_psql('postgres',
		"CREATE SUBSCRIPTION $name CONNECTION '$conn' PUBLICATION $pubs $options");
	wait_ready($pub, $sub, $name);
}

# The core helper also accepts SYNCDONE. Registration needs READY.
sub wait_ready
{
	my ($pub, $sub, $name) = @_;
	$sub->wait_for_subscription_sync($pub, $name);
	$sub->poll_query_until('postgres', qq{
SELECT NOT EXISTS (SELECT FROM pg_subscription_rel r
JOIN pg_subscription s ON s.oid = r.srsubid
WHERE s.subname = '$name' AND r.srsubstate <> 'r')})
	  or die "initial sync on $name did not reach READY";
}

# After ADD/SET PUBLICATION, the previous sender may still report catch-up.
sub wait_channel
{
	my ($pub, $sub, $name) = @_;
	wait_ready($pub, $sub, $name);
	$pub->poll_query_until('postgres', qq{
SELECT EXISTS (
    SELECT FROM pg_stat_replication r JOIN pg_stat_activity a USING (pid)
    WHERE r.application_name = '$name' AND r.state = 'streaming'
      AND a.query LIKE '%"p_ddl"%')})
	  or die "the new sender on $name did not start streaming p_ddl";
}

# On a direct link, use the old route to confirm a fresh publication cutoff.
sub publication_cutoff
{
	my ($pub, $sub, $name, $marker) = @_;
	my $cutoff = $pub->lsn('insert');
	$pub->safe_psql('postgres', $marker);
	$sub->poll_query_until('postgres', qq{
SELECT remote_lsn > '$cutoff' FROM pg_subscription s
JOIN pg_replication_origin_status ON external_id = 'pg_' || s.oid
WHERE subname = '$name'})
	  or die "$name did not apply the marker after $cutoff";
	return $cutoff;
}

# Hold the blocking lock until shutdown so the apply worker cannot race
# past the intended statement between polling and stopping the server.
sub wait_apply_lock
{
	my ($sub, $name, $table) = @_;
	my $waiting = qq{
SELECT pid FROM pg_locks JOIN pg_stat_subscription USING (pid)
WHERE subname = '$name' AND worker_type = 'apply'
  AND relation = '$table'::regclass AND mode = 'AccessExclusiveLock' AND NOT granted};
	$sub->poll_query_until('postgres', "SELECT EXISTS ($waiting)")
	  or die "$name did not reach the lock on $table";
	return $sub->safe_psql('postgres', $waiting);
}

# Send one statement while the caller holds a lock. A wrong blocker or an
# early completion must fail the assertion without waiting for a timeout.
# Omit the PID only when another waiter can be ahead in the same queue.
sub wait_for_ddl
{
	my ($node, $session, $id, $sql, $holder) = @_;
	my $pid = $session->query_safe('SELECT pg_backend_pid()');
	$session->query_until(qr/starting/, "\\echo starting\n/* $id */ $sql;\n");
	my $blocked = "cardinality(pg_blocking_pids($pid)) > 0";
	$node->poll_query_until('postgres', qq{
SELECT $blocked OR (state LIKE 'idle%' AND query LIKE '/* $id */%')
FROM pg_stat_activity WHERE pid = $pid}) or die "$id second command stalled";
	my $expected = defined $holder ? "$holder = ANY(pg_blocking_pids($pid))" : $blocked;
	Test::More::is($node->safe_psql('postgres', "SELECT $expected"), 't', "$id\@wait");
}

# Poll only while a marker can still arrive. A zero timeout allows one
# observation before reporting a missing table or pending row.
sub wait_payment
{
	my ($sub, $name, $marker, $timeout) = @_;
	$timeout //= $PostgreSQL::Test::Utils::timeout_default;
	my $deadline = time + $timeout;
	my $delay = 2_000;
	my $subscription = qq{FROM pg_subscription s
LEFT JOIN pg_subscription_rel r ON r.srsubid = s.oid AND r.srrelid = to_regclass('public.payments')
WHERE subname = '$name'
  AND subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())};
	# Check the mapping and marker in the same snapshot as subenabled.
	my $read = qq{
SELECT CASE WHEN NOT subenabled THEN 'disabled'
            WHEN srsubstate IS NULL THEN 'unmapped'
            WHEN srsubstate <> 'r' THEN 'not ready'
            ELSE (SELECT CASE count(*) WHEN 0 THEN 'pending' WHEN 1 THEN 'arrived'
                         ELSE 'duplicate' END FROM public.payments WHERE id = $marker)
       END $subscription};
	# Before bootstrap, even parsing the table reference would end a psql
	# session with ON_ERROR_STOP. Stop probing for the table once it exists.
	my $sql = qq{
SELECT to_regclass('public.payments') IS NOT NULL AS ddlsync_has_payments \\gset
\\if :ddlsync_has_payments
$read;
\\else
SELECT CASE WHEN subenabled THEN 'no table' ELSE 'disabled' END $subscription;
\\endif};
	while (1)
	{
		my $state = $sub->can('query_safe')
		  ? $sub->query_safe($sql, verbose => 0)
		  : $sub->safe_psql('postgres', $sql);
		return 'no subscription' if $state eq '';
		return $state unless $state eq 'pending' || $state eq 'no table';
		die "timed out waiting for payment $marker on $name ($state)" if time >= $deadline;
		$sql = $read if $state eq 'pending';
		usleep($delay);
		$delay *= 2 if $delay < 64_000;
	}
}

# The caller commits a unique payment after each migration.
sub check_payment
{
	my ($sub, $name, $marker, $label) = @_;
	my $state = wait_payment($sub, $name, $marker);
	Test::More::is($state, 'arrived', $label // "payment $marker arrived once")
	  or Test::More::BAIL_OUT("payment $marker on $name: $state");
}

1;
