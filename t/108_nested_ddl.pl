# Copyright (c) 2026, PostgreSQL Global Development Group

# A trigger can emit a row or an event before the outer utility hook returns.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $common = 'CREATE SCHEMA store; CREATE TABLE payments(id int PRIMARY KEY)';
my $pub = node('pub', "$common; CREATE PUBLICATION p_biz FOR ALL TABLES");
my $sub = node('sub', $common);
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');
my $marker = 0;
$pub->safe_psql('postgres', q{
CREATE UNLOGGED TABLE audit(note text);
CREATE FUNCTION act_once() RETURNS event_trigger LANGUAGE plpgsql AS $$
DECLARE
    setting text := 'test.' || tg_event;
    action text := current_setting(setting, true);
BEGIN
    IF action <> '' THEN
        PERFORM set_config(setting, '', true);
        EXECUTE action;
    END IF;
END;
$$;
CREATE EVENT TRIGGER on_start ON ddl_command_start
    WHEN TAG IN ('ALTER TABLE','ALTER SCHEMA') EXECUTE FUNCTION act_once();
CREATE EVENT TRIGGER on_end ON ddl_command_end
    WHEN TAG IN ('ALTER TABLE','CREATE INDEX') EXECUTE FUNCTION act_once()});

sub send_marker
{
	my ($id) = @_;
	$marker++;
	$pub->safe_psql('postgres', "INSERT INTO payments VALUES ($marker)");
	check_payment($sub, 'sales', $marker, "$id\@progress");
}

# Keep a broken build from delivering an out-of-order command to this shared
# subscriber. On the expected ERROR, psql stops before the explicit ROLLBACK.
sub rejected
{
	my ($id, $outer, $inner, $state, $when) = @_;
	$when //= 'end';
	my $count = 'SELECT count(*) FROM ddlsync.ddl_channel';
	my $events = $pub->safe_psql('postgres', $count);
	my $before = $pub->safe_psql('postgres', $state);
	my ($rc, undef, $err) = $pub->psql('postgres', qq{
\\set VERBOSITY verbose
BEGIN;
SET LOCAL test.ddl_command_$when = \$cmd\$$inner\$cmd\$;
$outer;
ROLLBACK});
	ok($rc && $err =~ /0A000:/ && $err =~ /HINT:/, "$id\@error")
	  or diag($err || "accepted $inner during $outer");
	is($pub->safe_psql('postgres', $count), $events, "$id\@events");
	is($pub->safe_psql('postgres', $state), $before, "$id\@rollback");
}

sub both
{
	my ($id, $sql, $want) = @_;
	is($pub->safe_psql('postgres', $sql), $want, "$id\@publisher");
	is($sub->safe_psql('postgres', $sql), $want, "$id\@subscriber");
}

# The column must precede its comment. Unrelated audit writes remain local.
$pub->safe_psql('postgres', q{
CREATE TABLE orders(id int PRIMARY KEY);
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1)});
my $outer = 'ALTER TABLE orders ADD qty int';
my $inner = "COMMENT ON COLUMN orders.qty IS 'units'";
my $column = q{
SELECT attname, col_description(attrelid, attnum) FROM pg_attribute
WHERE attrelid='orders'::regclass AND attnum > 0 ORDER BY attnum};
rejected('CON-27.comment', $outer, $inner, $column);
$pub->safe_psql('postgres', qq{
BEGIN;
SET LOCAL test.ddl_command_end = 'INSERT INTO audit VALUES (''added'')';
$outer;
$inner;
INSERT INTO orders VALUES (2,5);
COMMIT});
send_marker('CON-27.comment');
is($pub->safe_psql('postgres', 'TABLE audit'), 'added', 'CON-27.comment@audit');
both('CON-27.comment', "$column; TABLE orders ORDER BY id", "id|\nqty|units\n1|\n2|5");

# Dependent actions can target a different registered table. Check actual
# object dependencies, not just the text of a deparsed regclass constant.
for my $case (qw(default identity check partial expression newindex independent))
{
	my $id = "CON-28.$case";
	my $jobs = "jobs_$case";
	my $new = "archived_$case";
	my $seq = "${jobs}_id_seq";
	my $bill = "invoices_$case";
	my $ref = $case eq 'default' ? '' : ', job regclass';
	$pub->safe_psql('postgres', qq{
CREATE TABLE $jobs(id int PRIMARY KEY);
CREATE TABLE $bill(id int PRIMARY KEY $ref);
SELECT ddlsync.register_table('$jobs');
SELECT ddlsync.register_table('$bill');
INSERT INTO $jobs VALUES (7);
INSERT INTO $bill(id) VALUES (8)});
	my $test = "job = '$new'::regclass";
	my $first = $case eq 'identity' ? "ALTER TABLE $jobs ALTER id ADD GENERATED ALWAYS AS IDENTITY"
	  : $case eq 'newindex' ? "CREATE INDEX $new ON $jobs(id)"
	  : $case eq 'independent' ? "ALTER TABLE $jobs ADD qty int DEFAULT 5"
	  : "ALTER TABLE $jobs RENAME TO $new";
	my %next = (
		default => "ALTER TABLE $bill ADD job regclass DEFAULT '$new'::regclass",
		identity => "ALTER TABLE $bill ALTER id SET DEFAULT nextval('$seq'::regclass)",
		check => "ALTER TABLE $bill ADD CONSTRAINT bound CHECK ($test)",
		partial => "CREATE INDEX selected ON $bill(id) WHERE $test",
		expression => "CREATE INDEX computed ON $bill (($test))",
		'newindex' => "ALTER TABLE $bill ALTER job SET DEFAULT '$new'::regclass",
		independent => "ALTER TABLE $bill ADD qty int DEFAULT 3");
	my $second = $next{$case};
	if ($case eq 'independent')
	{
		$pub->safe_psql('postgres',
			"SET test.ddl_command_end = \$cmd\$$second\$cmd\$; $first");
		send_marker($id);
		both($id, "TABLE $jobs; TABLE $bill", "7|5\n8||3");
		next;
	}
	my $state = qq{
SELECT to_regclass('$jobs'), to_regclass('$new'), to_regclass('$seq');
SELECT attname, attidentity, atthasdef FROM pg_attribute
WHERE attrelid IN (to_regclass('$jobs'), '$bill'::regclass) AND attnum > 0 ORDER BY attrelid, attnum;
SELECT count(*) FROM pg_constraint WHERE conrelid='$bill'::regclass;
SELECT count(*) FROM pg_index WHERE indrelid='$bill'::regclass};
	rejected($id, $first, $second, $state);
	my $write = $case eq 'identity' ? "INSERT INTO $bill DEFAULT VALUES"
	  : $case eq 'default' ? "INSERT INTO $bill(id) VALUES (9)"
	  : "INSERT INTO $bill VALUES (9,'$new')";
	$pub->safe_psql('postgres', "BEGIN; $first; $second; $write; COMMIT");
	send_marker($id);
	my $target = $case eq 'identity' ? $seq : $new;
	my $binding = $case eq 'check'
	  ? "classid='pg_constraint'::regclass AND objid IN (SELECT oid FROM pg_constraint WHERE conrelid='$bill'::regclass)"
	  : $case eq 'partial' || $case eq 'expression'
	  ? "classid='pg_class'::regclass AND objid IN (SELECT indexrelid FROM pg_index WHERE indrelid='$bill'::regclass)"
	  : "classid='pg_attrdef'::regclass AND objid IN (SELECT oid FROM pg_attrdef WHERE adrelid='$bill'::regclass)";
	my $rows = $case eq 'identity' ? "1|\n8|" : $case eq 'default' ? "8|$new\n9|$new" : "8|\n9|$new";
	both($id, qq{
SELECT count(*) FROM pg_depend WHERE refclassid='pg_class'::regclass AND refobjid='$target'::regclass AND $binding;
TABLE $bill ORDER BY id}, "1\n$rows");
}

# Changing the typmod is only one way to invalidate an early write. A
# dropped check or NOT NULL also changes what the subscriber will accept.
for my $case (qw(update insert both merge null check start delete))
{
	my $id = "CON-29.$case";
	my $table = "sales_$case";
	$pub->safe_psql('postgres', qq{
CREATE TABLE $table(id int PRIMARY KEY, amount numeric(8,1) NOT NULL CONSTRAINT positive CHECK (amount>0));
SELECT ddlsync.register_table('$table');
INSERT INTO $table VALUES (1,10.1),(2,20.2)});
	my $alter = "ALTER TABLE $table " . ($case eq 'null' ? 'ALTER amount DROP NOT NULL'
	  : $case eq 'check' ? 'DROP CONSTRAINT positive' : 'ALTER amount TYPE numeric(8,2)');
	my $update = "UPDATE $table SET amount=12.34 WHERE id=1";
	my $insert = "INSERT INTO $table VALUES (3,42.57)";
	my %actions = (
		insert => $insert, update => $update, both => "$update; $insert",
		merge => "MERGE INTO $table d USING (VALUES (1,12.34),(3,42.57)) s(id,v) ON d.id=s.id
			WHEN MATCHED THEN UPDATE SET amount=s.v WHEN NOT MATCHED THEN INSERT VALUES(s.id,s.v)",
		null => "INSERT INTO $table VALUES (3,NULL)",
		check => "INSERT INTO $table VALUES (3,-5)",
		start => $update, delete => "SELECT id FROM $table FOR UPDATE; DELETE FROM $table WHERE id=1");
	my $write = $actions{$case};
	my $state = qq{
SELECT format_type(atttypid,atttypmod), attnotnull,
       EXISTS (SELECT FROM pg_constraint WHERE conrelid=attrelid AND conname='positive')
FROM pg_attribute WHERE attrelid='$table'::regclass AND attname='amount';
SELECT string_agg(id || '=' || coalesce(trim_scale(amount)::text,'null'), ',' ORDER BY id) FROM $table};
	my $trial = "$alter; $write";
	if ($case eq 'start' || $case eq 'delete')
	{
		my $when = $case eq 'start' ? 'start' : 'end';
		$trial = "SET LOCAL test.ddl_command_$when = \$cmd\$$write\$cmd\$; $alter";
	}
	else
	{
		rejected($id, $alter, $write, $state);
	}
	$pub->safe_psql('postgres', qq{
BEGIN;
UPDATE $table SET amount=21.26 WHERE id=2;
$trial;
INSERT INTO $table VALUES (4,33.17);
COMMIT});
	send_marker($id);
	my $def = $case eq 'null' ? 'numeric(8,1)|f|t'
	  : $case eq 'check' ? 'numeric(8,1)|t|f' : 'numeric(8,2)|t|t';
	my $one = $case eq 'delete' ? '' : $case eq 'start' ? '1=12.3,'
	  : $case =~ /^(update|both|merge)$/ ? '1=12.34,' : '1=10.1,';
	my $three = $case eq 'null' ? '3=null,' : $case eq 'check' ? '3=-5,'
	  : $case =~ /^(insert|both|merge)$/ ? '3=42.57,' : '';
	my $four = $case eq 'null' || $case eq 'check' ? '4=33.2' : '4=33.17';
	both($id, $state, "$def\n${one}2=21.3,$three$four");
}

$pub->safe_psql('postgres', 'CREATE TABLE store.stock(id int PRIMARY KEY)');
my $stock = q{
SELECT to_regclass('store.stock'), to_regclass('bin.stock'),
       (SELECT count(*) FROM ddlsync.managed_tables WHERE relid=to_regclass('store.stock'))};
my $rename = 'ALTER SCHEMA store RENAME TO bin';
rejected('CON-30.register', $rename, "SELECT ddlsync.register_table('store.stock')", $stock, 'start');
$pub->safe_psql('postgres', qq{
BEGIN;
$rename;
SELECT ddlsync.register_table('bin.stock');
INSERT INTO bin.stock VALUES (1);
COMMIT});
send_marker('CON-30.register');
both('CON-30.register', q{
SELECT to_regclass('store.stock'), relid FROM ddlsync.managed_tables WHERE relid='bin.stock'::regclass;
TABLE bin.stock}, "|bin.stock\n1");

$_->stop for ($sub, $pub);
done_testing();
