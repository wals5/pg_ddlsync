# Copyright (c) 2026, PostgreSQL Global Development Group

# Only a marker on the requested, enabled subscription proves progress.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe wait_payment check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sales');
my $session = $sub->background_psql('postgres');
my @clients = (['node', $sub], ['session', $session]);

sub observe
{
	my ($check, $marker, $expected, $name) = @_;
	$name //= 'sales';
	for my $client (@clients)
	{
		my ($mode, $db) = @$client;
		my $label = "PROG-01.$mode\@$check payment $marker on $name reports $expected";
		if ($expected eq 'arrived')
		{
			check_payment($db, $name, $marker, $label);
		}
		elsif ($expected eq 'pending' || $expected eq 'no table')
		{
			# Exercise the timeout branch without measuring wall time.
			eval { wait_payment($db, $name, $marker, 0) };
			like($@, qr/timed out waiting for payment $marker on $name \($expected\)/, $label);
		}
		else
		{
			is(wait_payment($db, $name, $marker, 0), $expected, $label);
		}
	}
}

observe('bootstrap', 1, 'no table');
# A local table with a matching row is not part of this subscription yet.
$sub->safe_psql('postgres', 'CREATE TABLE payments(id int PRIMARY KEY); INSERT INTO payments VALUES(1)');
observe('unmapped', 1, 'unmapped');
$sub->safe_psql('postgres', 'DROP TABLE payments');
# Leave id non-unique so the same stream can also deliver duplicate markers.
$pub->safe_psql('postgres', q{
CREATE TABLE payments(id int NOT NULL);
SELECT ddlsync.register_table('payments');
INSERT INTO payments VALUES (1)});
observe('initial', 1, 'arrived');
observe('wrong', 1, 'no subscription', 'other');
observe('pending', 2, 'pending');

$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales DISABLE');
$pub->poll_query_until('postgres',
	q{SELECT NOT active FROM pg_replication_slots WHERE slot_name = 'sales'})
  or die 'sales still connected';
$pub->safe_psql('postgres', 'INSERT INTO payments VALUES (2), (3), (3)');
observe('stale', 1, 'disabled');
observe('queued', 2, 'disabled');
$sub->safe_psql('postgres', 'ALTER SUBSCRIPTION sales ENABLE');
observe('resumed', 2, 'arrived');
observe('duplicate', 3, 'duplicate');
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION sales');
observe('dropped', 2, 'no subscription');

# The next subscription sees the previous one's rows during initial copy.
$sub->append_conf('postgresql.conf', 'max_sync_workers_per_subscription = 0');
$sub->reload;
$sub->poll_query_until('postgres', "SELECT current_setting('max_sync_workers_per_subscription') = '0'")
  or die 'initial copy workers still enabled';
my $conn = $pub->connstr . ' dbname=postgres';
$sub->safe_psql('postgres', "CREATE SUBSCRIPTION copying CONNECTION '$conn' PUBLICATION p_biz");
observe('copying', 2, 'not ready', 'copying');
$sub->safe_psql('postgres', 'DROP SUBSCRIPTION copying');

$session->quit;
$sub->stop;
$pub->stop;
done_testing();
