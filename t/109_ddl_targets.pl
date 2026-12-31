# Copyright (c) 2026, PostgreSQL Global Development Group

# A start trigger runs after the utility hook's initial name lookup.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $base = 'CREATE SCHEMA branch; CREATE TABLE payments(id int PRIMARY KEY)';
my $pub = node('pub', "$base; CREATE PUBLICATION p_biz FOR ALL TABLES");
my $sub = node('sub', $base);
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');
$pub->safe_psql('postgres', q{
CREATE FUNCTION redirect() RETURNS event_trigger LANGUAGE plpgsql AS $$
DECLARE
    action text := current_setting('test.redirect', true);
BEGIN
    IF action <> '' THEN
        PERFORM set_config('test.redirect', '', true);
        IF action = 'switch' THEN
            PERFORM set_config('search_path', 'branch,public', true);
        ELSE
            EXECUTE action;
        END IF;
        RAISE NOTICE 'ran start trigger';
    END IF;
END;
$$;
CREATE EVENT TRIGGER redirect ON ddl_command_start
    WHEN TAG IN ('ALTER TABLE','COMMENT','CREATE INDEX','REINDEX')
    EXECUTE FUNCTION redirect();
CREATE FUNCTION restore_path() RETURNS event_trigger LANGUAGE plpgsql AS $$
BEGIN
    IF current_setting('test.restore', true) = 'yes' THEN
        PERFORM set_config('search_path', 'public,pg_catalog', true);
    END IF;
END;
$$;
CREATE EVENT TRIGGER restore_path ON ddl_command_end
    WHEN TAG IN ('ALTER TABLE') EXECUTE FUNCTION restore_path()});
my $marker = 0;

sub progress
{
	my ($id) = @_;
	$marker++;
	$pub->safe_psql('postgres', "INSERT INTO payments VALUES ($marker)");
	check_payment($sub, 'sales', $marker, "$id\@progress");
}

my $n = 0;
for my $op (qw(rename comment index reindex-index reindex-table))
{
	for my $scope (qw(qualified bare))
	{
		for my $path (qw(stable switch))
		{
			my $id = "CON-31.$op-$scope-$path";
			$n++;
			my $name = "items$n";
			my $index = "target$n";
			my $new = "archived$n";
			my $reindex = $op =~ /^reindex/;
			my $prefix = $scope eq 'bare' ? '' : 'public.';
			my $table = "$prefix$name";
			my $sql = '';
			for my $schema (qw(public branch))
			{
				my $rel = "$schema.$name";
				$sql .= "CREATE TABLE $rel(id int PRIMARY KEY, ref regclass);";
				$sql .= "CREATE UNIQUE INDEX $index ON $rel(id);" if $reindex;
				$sql .= "SELECT ddlsync.register_table('$rel');";
			}
			# Only the branch index is referenced. A concurrent rebuild
			# of its public namesake must remain possible.
			$sql .= "ALTER TABLE branch.$name ADD hit boolean GENERATED ALWAYS AS
				(ref = 'branch.$index'::regclass) STORED;" if $reindex;
			my $ref = $reindex ? "branch.$index" : "branch.$name";
			$pub->safe_psql('postgres', "$sql
				INSERT INTO public.$name VALUES (1);
				INSERT INTO branch.$name VALUES (1,'$ref')");
			$pub->wait_for_catchup('sales');
			my %commands = (
				rename => "ALTER TABLE $table RENAME TO $new",
				comment => "COMMENT ON TABLE $table IS 'selected'",
				index => "CREATE INDEX $index ON $table(id)",
				'reindex-index' => "REINDEX INDEX CONCURRENTLY $prefix$index",
				'reindex-table' => "REINDEX TABLE CONCURRENTLY $table");
			my $events = "SELECT count(*) FROM ddlsync.ddl_channel WHERE op_type='ddl' AND table_name='$name'";
			my $before = $pub->safe_psql('postgres', $events);
			my $oids = "SELECT 'public.$index'::regclass::oid, 'branch.$index'::regclass::oid";
			my %old;
			if ($reindex)
			{
				$old{$_->name} = $_->safe_psql('postgres', $oids) for ($pub, $sub);
			}
			my $action = $path eq 'switch' ? 'switch' : '';
			my ($rc, undef, $err) = $pub->psql('postgres', qq{
SET search_path=public,branch;
SET test.redirect='$action';
$commands{$op}});
			ok(!$rc && ($path eq 'stable' || $err =~ /ran start trigger/), "$id\@command") or diag $err;
			if ($reindex)
			{
				is($pub->safe_psql('postgres', $events), $before, "$id\@channel");
			}
			else
			{
				is($pub->safe_psql('postgres', qq{
SELECT schema_name, ddl_sql LIKE '%public.$name%' FROM ddlsync.ddl_channel
WHERE op_type='ddl' AND table_name='$name'}), 'public|t', "$id\@channel");
			}
			my $target = $op eq 'rename' ? $new : $name;
			my $catalog = $op eq 'rename'
			  ? "SELECT to_regclass('public.$new') IS NOT NULL, to_regclass('branch.$name') IS NOT NULL"
			  : $op eq 'comment'
			  ? "SELECT obj_description('public.$name'::regclass,'pg_class')='selected',
			            obj_description('branch.$name'::regclass,'pg_class') IS NULL"
			  : "SELECT to_regclass('public.$index') IS NOT NULL, to_regclass('branch.$index') IS NULL";
			my $valid = 1;
			for my $node ($pub, $sub)
			{
				my $side = $node->name;
				my ($query, $want) = ($catalog, 't|t');
				if ($reindex)
				{
					my ($p, $b) = split /\|/, $old{$side};
					$query = "SELECT 'public.$index'::regclass::oid <> $p, 'branch.$index'::regclass::oid = $b";
					$want = $side eq 'pub' ? 't|t' : 'f|t';
				}
				$pub->wait_for_catchup('sales') if $side eq 'sub';
				$valid = 0 unless is($node->safe_psql('postgres', $query), $want, "$id\@$side");
			}
			# Don't poison the shared subscription by writing to a name
			# absent on the peer when testing a broken rename.
			next if !$valid && $op eq 'rename';
			$pub->safe_psql('postgres', qq{
INSERT INTO public.$target VALUES (2);
INSERT INTO branch.$name VALUES (2,'$ref')});
			progress($id);
			my $read = "SELECT id FROM public.$target ORDER BY id; TABLE branch.$name ORDER BY id";
			my $suffix = $reindex ? '|t' : '';
			my $want = "1\n2\n1|$ref$suffix\n2|$ref$suffix";
			is($pub->safe_psql('postgres', $read), $want, "$id\@rows-a");
			is($sub->safe_psql('postgres', $read), $want, "$id\@rows-b");
		}
	}
}

# A trigger can expose a hidden table or rename a registered one into a
# previously missing name even when the caller qualified that name.
for my $case (qw(hidden restored bare qualified))
{
	my $id = "CON-32.$case";
	my $hidden = $case eq 'hidden' || $case eq 'restored';
	my $name = $hidden ? "branch.$case" : "public.src_$case";
	my $restore = $case eq 'restored' ? 'yes' : 'no';
	my $ghost = "ghost_$case";
	my $missing = $hidden ? $case : $case eq 'bare' ? $ghost : "public.$ghost";
	my $action = $hidden ? 'switch' : "ALTER TABLE $name RENAME TO $ghost";
	$pub->safe_psql('postgres', qq{
CREATE TABLE $name(id int PRIMARY KEY);
SELECT ddlsync.register_table('$name');
INSERT INTO $name VALUES (1)});
	my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
	my $before = $pub->safe_psql('postgres', $events);
	my ($rc, undef, $err) = $pub->psql('postgres', qq{
\\set VERBOSITY verbose
SET search_path=public,pg_catalog;
SET test.restore='$restore';
SET test.redirect='$action';
ALTER TABLE IF EXISTS $missing ADD COLUMN unexpected int});
	ok(!$rc || $err =~ /0A000:/, "$id\@command") or diag $err;
	is($pub->safe_psql('postgres', $events), $before, "$id\@channel");
	my $state = qq{
SELECT to_regclass('$name') IS NOT NULL, to_regclass('public.$ghost') IS NULL,
       NOT EXISTS (SELECT FROM pg_attribute WHERE attrelid=to_regclass('$name') AND attname='unexpected')};
	my $valid = is($pub->safe_psql('postgres', $state), 't|t|t', "$id\@pub");
	progress($id);
	is($sub->safe_psql('postgres', $state), 't|t|t', "$id\@sub");
	next unless $valid;
	$pub->safe_psql('postgres', "INSERT INTO $name(id) VALUES (2)");
	$pub->wait_for_catchup('sales');
	is($sub->safe_psql('postgres', "SELECT id FROM $name ORDER BY id"), "1\n2", "$id\@rows");
}

for my $case (qw(column constraint))
{
	my $target = $case eq 'column' ? 'COLUMN branch.hidden.unknown'
	  : 'CONSTRAINT unknown ON branch.hidden';
	my $code = $case eq 'column' ? '42703' : '42704';
	my ($rc, undef, $err) = $pub->psql('postgres',
		"\\set VERBOSITY verbose\nCOMMENT ON $target IS 'note'");
	ok($rc && $err =~ /$code:/, "CON-32.$case\@error") or diag $err;
}

$_->stop for ($sub, $pub);
done_testing();
