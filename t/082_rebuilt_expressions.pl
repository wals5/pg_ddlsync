# Copyright (c) 2026, PostgreSQL Global Development Group

# ALTER TYPE can turn a numeric comparison into an ordering of local OIDs.
use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Utils qw(slurp_file);
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
sub source { $pub->safe_psql('postgres', shift); }
sub target { $sub->safe_psql('postgres', shift); }
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');

source(q{
CREATE TABLE alpha(i int);
CREATE TABLE beta(i int);
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')});
target('CREATE TABLE beta(i int); CREATE TABLE alpha(i int)');
my $order = q{SELECT 'alpha'::regclass::oid < 'beta'::regclass::oid};
is(source($order) . target($order), 'tf', 'the same references sort in opposite orders');

my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
my $marker = 0;
for my $key (qw(check index partial))
{
	my $id = "DEP-12.$key";
	my $table = "refs_$key";
	my $check = $key eq 'check';
	my $format = $check ? "ALTER TABLE $table ADD CONSTRAINT %s CHECK (a %s b)"
	  : $key eq 'index' ? "CREATE UNIQUE INDEX %s ON $table ((CASE WHEN a %s b THEN tag ELSE id END))"
	  : "CREATE UNIQUE INDEX %s ON $table(tag) WHERE a %s b";
	my $bad = sprintf($format, "ordered_$key", $check ? '<' : '>');
	my $good = sprintf($format, "portable_$key", $check ? '<>' : '=');
	my $drop = $check ? "ALTER TABLE $table DROP CONSTRAINT ordered_$key" : "DROP INDEX ordered_$key";
	my $change = "ALTER TABLE $table ALTER a TYPE regclass, ALTER b TYPE regclass";
	my $schema = "\\set table public.$table\n\\i tools/schema.sql";
	my $error = qr/"ordered_$key".*node-local OID/;
	source(qq{
CREATE TABLE $table(id int PRIMARY KEY, a oid, b oid, tag int);
$bad;
SELECT ddlsync.register_table('$table')});
	my $before = source($schema);
	my $count = source($events);
	my ($failed, undef, $reason) = $pub->psql('postgres', "\\set VERBOSITY verbose\n$change");
	ok($failed && $reason =~ /0A000:.*$error/, "$id\@publisher") or diag($reason);
	is(source($events), $count, "$id\@events");
	is(source($schema), $before, "$id\@rollback original types and rule survive");
	next unless $failed;

	# Keep the incompatible object only on the subscriber. The publisher
	# now uses equality or inequality, which is portable on both nodes.
	source("$drop; $good");
	$pub->wait_for_catchup('sales');
	target("BEGIN; SET LOCAL pg_ddlsync.allow_subscriber_ddl=on; $bad; COMMIT");
	$before = target($schema);
	my $start = -s $sub->logfile;
	++$marker;
	source("BEGIN; INSERT INTO payments VALUES ($marker); $change; COMMIT");
	my $paid = "SELECT count(*) FROM payments WHERE id=$marker";
	$sub->poll_query_until('postgres', qq{
SELECT NOT subenabled OR ($paid) > 0 FROM pg_subscription WHERE subname='sales'})
	  or die "no outcome for $id";
	like(slurp_file($sub->logfile, $start), $error, "$id\@subscriber");
	is(target($schema), $before, "$id\@unchanged subscriber restores both rules and types");
	is(target($paid), '0', "$id\@queued earlier payment rolls back with the change");

	target("BEGIN; SET LOCAL pg_ddlsync.allow_subscriber_ddl=on; $drop; COMMIT");
	target('ALTER SUBSCRIPTION sales ENABLE');
	check_payment($sub, 'sales', $marker, "$id\@retry");
	is(target($schema), source($schema), "$id\@object portable rule survives rebuilding");
	++$marker;
	source(qq{
INSERT INTO $table VALUES (1,'alpha','beta',7),(2,'alpha','beta',7);
INSERT INTO payments VALUES ($marker)});
	check_payment($sub, 'sales', $marker, "$id\@progress");
	is(target("SELECT id, a, b, tag, pg_typeof(a), pg_typeof(b) FROM $table ORDER BY id"),
		"1|alpha|beta|7|regclass|regclass\n2|alpha|beta|7|regclass|regclass",
		"$id\@rows distinct IDs with the same tag arrive once");
}

$sub->stop;
$pub->stop;
done_testing();
