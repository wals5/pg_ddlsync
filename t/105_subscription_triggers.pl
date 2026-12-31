# Copyright (c) 2026, PostgreSQL Global Development Group

# A lock taken by the outer command cannot stop a change in its own backend.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe publication_cutoff wait_channel);

my $table = 'CREATE TABLE orders(id int PRIMARY KEY)';
my $setup = q{
CREATE FUNCTION before_change() RETURNS event_trigger LANGUAGE plpgsql AS $$
DECLARE
    action text := current_setting('test.nested', true);
BEGIN
    IF action <> '' THEN
        PERFORM set_config('test.nested', '', true);
        EXECUTE action;
    END IF;
END;
$$;
CREATE EVENT TRIGGER before_change ON ddl_command_start
WHEN TAG IN ('CREATE SUBSCRIPTION', 'ALTER SUBSCRIPTION') EXECUTE FUNCTION before_change()};
my $state = q{
SELECT subname, substream, subpublications,
  coalesce((SELECT srsubstate FROM pg_subscription_rel
            WHERE srsubid=s.oid AND srrelid='ddlsync.ddl_channel'::regclass), '-')
FROM pg_subscription s ORDER BY subname};
my $native = q{CONNECTION 'dbname=postgres' PUBLICATION p_biz
WITH (connect=false, enabled=false, slot_name=NONE, streaming=off)};
my $channel = $native =~ s/p_biz/p_ddl/r;

sub nested
{
	my ($sub, $inner, $outer, $id) = @_;
	my ($rc, undef, $err) = $sub->psql('postgres',
		"\\set VERBOSITY verbose\nSET test.nested = \$cmd\$$inner\$cmd\$;\n$outer");
	ok($rc && $err =~ /0A000:.*subscription.*"sales"/, "$id\@error")
	  or diag($err || "accepted $inner during $outer");
	return $rc;
}

# A peer on either side of sales in name order must be rejected before
# the new channel mapping is created. Exercise both non-off modes too.
for my $op (qw(add set))
{
	for my $action (qw(on parallel aaa zzz))
	{
		my $id = "CON-25.$op-$action";
		my $pub = node("pub_$op$action", qq{
$table;
CREATE PUBLICATION p_biz FOR TABLE orders;
CREATE TABLE history(id int PRIMARY KEY);
CREATE PUBLICATION archive FOR TABLE history;
SET pg_ddlsync.require_ready_slot=off;
SELECT ddlsync.register_table('history')});
		my $sub = node("sub_$op$action", "$table; $setup");
		subscribe($pub, $sub, 'sales', 'p_biz', 'WITH (streaming=off)');
		my $cutoff = publication_cutoff($pub, $sub, 'sales', 'INSERT INTO orders VALUES (1)');
		my $pubs = $op eq 'add' ? 'p_ddl' : 'p_biz, p_ddl';
		my $outer = "ALTER SUBSCRIPTION sales $op PUBLICATION $pubs WITH (ddlsync_cutoff='$cutoff')";
		my $inner = $action eq 'aaa' || $action eq 'zzz'
		  ? "CREATE SUBSCRIPTION $action $channel"
		  : "ALTER SUBSCRIPTION sales SET (streaming=$action)";
		my $rejected = nested($sub, $inner, $outer, $id);
		is($sub->safe_psql('postgres', $state), 'sales|f|{p_biz}|-', "$id\@unchanged");
		if ($rejected)
		{
			$sub->safe_psql('postgres', $outer);
			wait_channel($pub, $sub, 'sales');
			is($sub->safe_psql('postgres', $state), 'sales|f|{p_biz,p_ddl}|r', "$id\@retry");
			is($sub->safe_psql('postgres', q{
SELECT to_regclass('history') IS NULL, count(*) FROM ddlsync.managed_tables}),
				't|0', "$id\@history");
			$pub->safe_psql('postgres', q{
SELECT ddlsync.register_table('orders');
ALTER TABLE orders ADD qty int DEFAULT 2;
INSERT INTO orders VALUES (2,3)});
			$pub->wait_for_catchup('sales');
			is($sub->safe_psql('postgres', 'TABLE orders ORDER BY id'), "1|2\n2|3", "$id\@rows");
		}
		$_->stop for ($sub, $pub);
	}
}

my $pub = node('source', "$table; CREATE PUBLICATION p_biz FOR TABLE orders");
my $sub = node('dest', "$table; $setup");
my $create = "CREATE SUBSCRIPTION sales CONNECTION '" . $pub->connstr
  . " dbname=postgres' PUBLICATION p_biz, p_ddl";
my $rc = nested($sub, "CREATE SUBSCRIPTION aaa $channel", $create, 'CON-26.create');
is($sub->safe_psql('postgres', $state), '', 'CON-26.create@unchanged');
is($pub->safe_psql('postgres', q{SELECT count(*) FROM pg_replication_slots WHERE slot_name='sales'}),
	'0', 'CON-26.create@slot');
if (!$rc)
{
	$sub->safe_psql('postgres', 'DROP SUBSCRIPTION sales; DROP SUBSCRIPTION aaa');
}
$sub->safe_psql('postgres', $create);
wait_channel($pub, $sub, 'sales');
is($sub->safe_psql('postgres', $state), 'sales|f|{p_biz,p_ddl}|r', 'CON-26.create@retry');
$sub->safe_psql('postgres', "CREATE SUBSCRIPTION dummy $native");
my $same = 'ALTER SUBSCRIPTION sales SET PUBLICATION p_biz, p_ddl WITH (refresh=false)';
my $before = $sub->safe_psql('postgres', $state);
for my $name (qw(sales dummy))
{
	my $other = $name eq 'sales' ? 'dummy' : 'sales';
	my $swap = "ALTER SUBSCRIPTION $name RENAME TO saved; ALTER SUBSCRIPTION $other RENAME TO $name";
	my $outer = $name eq 'sales' ? $same : 'ALTER SUBSCRIPTION dummy SET (streaming=on)';
	my $session = $sub->background_psql('postgres', on_error_stop => 0);
	my ($result) = $session->query(qq{
BEGIN;
SET LOCAL test.nested = '$swap';
$outer;
\\echo :SQLSTATE :LAST_ERROR_MESSAGE});
	like($result, qr/0A000 .*subscription.*"$name"/, "CON-26.$name\@error");
	# A failed nested command must not leave a guard in this backend.
	is(scalar $session->query("ROLLBACK; $same;\n\\echo :SQLSTATE"), '00000', "CON-26.$name\@retry");
	is(scalar $session->query($state), $before, "CON-26.$name\@unchanged");
	$session->quit;
}

# Editing an unrelated, native subscription from the trigger remains valid.
$sub->safe_psql('postgres', "SET test.nested = 'ALTER SUBSCRIPTION dummy SET (streaming=on)'; $same");
is($sub->safe_psql('postgres', $state), "dummy|t|{p_biz}|-\nsales|f|{p_biz,p_ddl}|r",
	'CON-26.native@control');
$_->stop for ($sub, $pub);
done_testing();
