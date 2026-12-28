# Copyright (c) 2026, PostgreSQL Global Development Group

# On a relay, adding the stored column goes through apply, not local ALTER.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Utils qw(slurp_file);
use Test::More;
use t::DDLSync qw(node subscribe wait_payment check_payment);

my $publication = 'CREATE PUBLICATION p_biz FOR ALL TABLES';
my $option = 'ALTER PUBLICATION p_biz SET';
my $tax = q{SELECT count(*) FROM pg_attribute
WHERE attrelid='invoice'::regclass AND attname='tax' AND attgenerated='s'};
my $rows = 'TABLE invoice ORDER BY id';
my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';

for my $end (qw(commit abort))
{
	my $id = "CON-10.$end";
	my $a = node("a_$end", $publication);
	my $b = node("b_$end", $publication);
	my $c = node("c_$end");
	subscribe($a, $b, 'ab', undef, 'WITH (disable_on_error=true)');
	subscribe($b, $c, 'bc', undef, 'WITH (disable_on_error=true)');
	$a->safe_psql('postgres', q{
CREATE TABLE invoice(id int PRIMARY KEY, price int);
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('invoice');
SELECT ddlsync.register_table('payments');
INSERT INTO invoice VALUES (1,70);
INSERT INTO payments VALUES (1)});
	check_payment($c, 'bc', 1, "$id\@setup");
	my $before = $b->safe_psql('postgres', $events);
	my $holder = $b->background_psql('postgres');
	my $pid = $holder->query_safe(qq{
BEGIN;
$option (publish_generated_columns='stored');
SELECT pg_backend_pid()});
	my $offset = -s $b->logfile;
	$a->safe_psql('postgres', q{
BEGIN;
INSERT INTO payments VALUES (2);
ALTER TABLE invoice ADD tax int GENERATED ALWAYS AS (price/10) STORED;
COMMIT});

	my $blocked = qq{SELECT EXISTS (SELECT 1 FROM pg_stat_subscription
WHERE subname='ab' AND $pid = ANY(pg_blocking_pids(pid)))};
	$b->poll_query_until('postgres', qq{
SELECT ($blocked) OR ($tax)>0 OR NOT subenabled FROM pg_subscription WHERE subname='ab'})
	  or die "$id no outcome for incoming ALTER";
	is($b->safe_psql('postgres', $blocked), 't', "$id\@wait");
	$holder->query_safe($end);
	$holder->quit;

	if ($end eq 'commit')
	{
		my $state = wait_payment($b, 'ab', 2);
		is($state, 'disabled', "$id\@blocked");
		like(slurp_file($b->logfile, $offset), qr/publication "p_biz".*invoice.*tax/, "$id\@reason");
		is($b->safe_psql('postgres', "SELECT ($tax), ($events), (SELECT count(*) FROM payments)"),
			"0|$before|1", "$id\@atomic");
		is($c->safe_psql('postgres', "SELECT ($tax), (SELECT count(*) FROM payments)"),
			'0|1', "$id\@downstream");
		$b->safe_psql('postgres', "$option (publish_generated_columns='none')");
		$b->safe_psql('postgres', 'ALTER SUBSCRIPTION ab ENABLE') if $state eq 'disabled';
	}

	check_payment($c, 'bc', 2, "$id\@resume");
	is($b->safe_psql('postgres', $events), $before + 1, "$id\@once");
	$a->safe_psql('postgres', 'INSERT INTO invoice VALUES (2,100); INSERT INTO payments VALUES (3)');
	check_payment($c, 'bc', 3, "$id\@progress");
	is($c->safe_psql('postgres', $rows), "1|70|7\n2|100|10", "$id\@rows");
	is($c->safe_psql('postgres', q{
SELECT subenabled,apply_error_count FROM pg_subscription JOIN pg_stat_subscription_stats ON oid=subid
WHERE pg_subscription.subname='bc'}), 't|0', "$id\@subscription");
	$c->stop;
	$b->stop;
	$a->stop;
}
done_testing();
