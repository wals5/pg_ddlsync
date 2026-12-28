# Copyright (c) 2026, PostgreSQL Global Development Group

# PostgreSQL deparses and reparses dependent rules during ALTER TYPE.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE SCHEMA prod; CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub', 'CREATE SCHEMA prod');
sub source { $pub->safe_psql('postgres', shift); }
sub target { $sub->safe_psql('postgres', shift); }
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');
source(q{CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')});

my $marker = 0;
sub migrate
{
	my ($sql, $label) = @_;
	++$marker;
	source("$sql; INSERT INTO public.payments VALUES ($marker)");
	check_payment($sub, 'sales', $marker, $label);
}

sub overload
{
	my ($name, $type, $condition) = @_;
	my $sql = "CREATE FUNCTION $name($type) RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT \$1 $condition'";
	source($sql);
	target($sql);
}

# Operators and their implementation functions can live in different schemas.
for my $type (qw(integer numeric bigint))
{
	my $schema = $type eq 'bigint' ? 'public' : 'prod';
	my $test = $type eq 'bigint' ? '< 10' : '>= 0';
	overload('prod.op_test', "$type,integer", $test);
	my $sql = "CREATE OPERATOR $schema.\@\@\@ (LEFTARG=$type, RIGHTARG=integer, FUNCTION=prod.op_test)";
	source($sql);
	target($sql);
}

for my $site (qw(check index partial))
{
	for my $kind (qw(float point array fallback missing operator any))
	{
		my $check = $site eq 'check';
		my $operator = $kind eq 'operator' || $kind eq 'any';
		my $binding = $operator || $kind eq 'fallback' || $kind eq 'missing';
		my $id = ($binding ? 'DEP-15' : 'DEP-14') . ".$site-$kind";
		my $table = "public.test_${site}_$kind";
		my $rule = "rule_${site}_$kind";
		my $name = "accept_${site}_$kind";
		my ($expr, $setting, $reason);
		if ($operator)
		{
			$expr = q{v OPERATOR(prod.@@@) } . ($kind eq 'any' ? 'ANY (ARRAY[0])' : '0');
			($setting, $reason) = ('search_path=prod,public', qr/operator.*schema/is);
		}
		elsif ($binding)
		{
			overload("prod.$name", 'integer', '>= 0');
			overload("public.$name", 'bigint', '< 10');
			overload("prod.$name", 'numeric', '>= 0') if $kind eq 'fallback';
			($expr, $setting, $reason) = ("prod.$name(v)", 'search_path=prod,public', qr/function.*schema/is);
		}
		elsif ($kind eq 'point')
		{
			($expr, $setting, $reason) =
				(q{v <= ('(0.9999999999999999,0)'::point)[0]}, 'extra_float_digits=0', qr/extra_float_digits/);
		}
		elsif ($kind eq 'float')
		{
			($expr, $setting, $reason) =
				(q{v <= '0.9999999999999999'::float8}, 'extra_float_digits=0', qr/extra_float_digits/);
		}
		else
		{
			($expr, $setting, $reason) =
				(q{v=0 OR (v::text = ANY ('{NULL,"NULL"}'::text[])) IS FALSE}, 'array_nulls=off', qr/array_nulls/);
		}
		my $create = $check ? "ALTER TABLE $table ADD CONSTRAINT $rule CHECK ($expr)"
		  : $site eq 'index' ? "CREATE UNIQUE INDEX $rule ON $table (($expr))"
		  : "CREATE UNIQUE INDEX $rule ON $table (code) WHERE $expr";
		migrate(qq{
CREATE TABLE $table(id int PRIMARY KEY, v int, code int, note int);
$create;
SELECT ddlsync.register_table('$table');
INSERT INTO $table VALUES (1,0,7,11)}, "$id\@setup");

		my $oid = $check
		  ? "SELECT oid FROM pg_constraint WHERE conrelid='$table'::regclass AND conname='$rule'"
		  : "SELECT 'public.$rule'::regclass::oid";
		my $state = qq{SELECT tableoid, pg_typeof(v), pg_typeof(note), ($oid), id, v, code, note,
    (SELECT count(*) FROM ddlsync.ddl_channel) FROM $table ORDER BY id};
		my $before = source($state);
		my $change = "ALTER TABLE $table ALTER v TYPE bigint";
		my ($rc, undef, $err) = $pub->psql('postgres',
			"\\set VERBOSITY verbose\nBEGIN; SET $setting; $change; ROLLBACK");
		ok($rc && $err =~ /0A000:/ && $err =~ /$rule/ && $err =~ $reason, "$id\@error")
		  or diag($err || "accepted $change under $setting");
		is(source($state), $before, "$id\@atomic");

		# The same settings are harmless when the rule is left in place.
		migrate("SET $setting; ALTER TABLE $table ALTER note TYPE bigint", "$id\@control");
		my $types = "SELECT pg_typeof(v), pg_typeof(note) FROM $table";
		is_deeply([source($types), target($types)], [('integer|bigint') x 2], "$id\@unrelated");

		overload("prod.$name", 'bigint', '>= 0') if $kind eq 'missing';
		migrate(qq{SET search_path=pg_catalog; SET extra_float_digits=3;
SET array_nulls=on; $change}, "$id\@retry");
		my $definition = $check ? "SELECT pg_get_constraintdef(($oid))" : "SELECT pg_get_indexdef(($oid))";
		is(target($definition), source($definition), "$id\@object");
		if ($binding)
		{
			my $catalog = $check ? 'pg_constraint' : 'pg_class';
			my ($cast, $class, $expected) = $operator
			  ? ('regoperator', 'pg_operator', 'prod.@@@(numeric,integer)')
			  : ('regprocedure', 'pg_proc', "prod.$name(" . ($kind eq 'fallback' ? 'numeric' : 'bigint') . ')');
			my $dep = qq{SELECT refobjid::$cast FROM pg_depend
WHERE classid='$catalog'::regclass AND objid=($oid) AND refclassid='$class'::regclass};
			is(source($dep), $expected, "$id\@dependency-pub");
			is(target($dep), $expected, "$id\@dependency-sub");
		}

		# The existing row satisfies the rule. The boundary row must fail
		# the CHECK, produce a distinct index key or miss the predicate.
		my $v = $binding ? -1 : 1;
		my $insert = "INSERT INTO $table VALUES (2,$v,7,3000000000)";
		for my $node ($pub, $sub)
		{
			my $label = "$id\@boundary-" . $node->name;
			my ($rc, $out, $err) = $node->psql('postgres',
				"\\set VERBOSITY verbose\nBEGIN; $insert RETURNING id; ROLLBACK");
			if ($check)
			{
				ok($rc && $err =~ /23514:.*$rule/, $label) or diag($err || "accepted $insert");
			}
			else
			{
				ok(!$rc && $out eq '2', $label) or diag($err || $out);
			}
		}
		migrate($check ? "INSERT INTO $table VALUES (3,0,7,3000000000)" : $insert, "$id\@progress");
		my $rows = "SELECT id,v,code,note,pg_typeof(v) FROM $table ORDER BY id";
		my $want = "1|0|7|11|bigint\n" . ($check ? '3|0' : "2|$v") . '|7|3000000000|bigint';
		is(source($rows), $want, "$id\@rows-pub");
		is(target($rows), $want, "$id\@rows-sub");
	}
}

# A new CHECK may reuse the name of a rule dropped in the same statement.
# Neither the old function schema nor the old literal limits the replacement.
overload('prod.before_change', 'integer', '>= 0');
overload('public.before_change', 'bigint', '< 10');
for my $kind (qw(constraint column))
{
	my $id = "DEP-16.$kind";
	my $table = "public.reuse_$kind";
	my $drop = $kind eq 'constraint' ? 'DROP CONSTRAINT valid' : 'DROP COLUMN note';
	migrate(qq{
CREATE TABLE $table(id int PRIMARY KEY, v int, note int,
    CONSTRAINT valid CHECK (prod.before_change(v) AND note < '0.9999999999999999'::float8));
SELECT ddlsync.register_table('$table');
INSERT INTO $table VALUES (1,0,0)}, "$id\@setup");
	my ($rc, undef, $err) = $pub->psql('postgres', qq{
SET extra_float_digits=0;
ALTER TABLE $table $drop, ALTER v TYPE bigint, ADD CONSTRAINT valid CHECK (public.before_change(v))});
	is($rc, 0, "$id\@replace") or diag($err);
	next if $rc;
	migrate("INSERT INTO $table(id,v) VALUES (2,-1)", "$id\@progress");
	my $rule = "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid='$table'::regclass AND conname='valid'";
	is(target($rule), source($rule), "$id\@object");
	is(target("SELECT id,v,pg_typeof(v) FROM $table ORDER BY id"), "1|0|bigint\n2|-1|bigint", "$id\@rows");
}

# A plain UNIQUE can take the name of an expression index lost with note.
migrate(q{
CREATE TABLE reuse_index(id int PRIMARY KEY, v int, note int);
CREATE INDEX old_index ON reuse_index((abs(note)));
SELECT ddlsync.register_table('reuse_index');
INSERT INTO reuse_index VALUES(1,1,1)}, 'DEP-16.index@setup');
my ($rc, undef, $err) = $pub->psql('postgres', q{
ALTER TABLE reuse_index DROP COLUMN note, ALTER v TYPE bigint, ADD CONSTRAINT old_index UNIQUE(v)});
is($rc, 0, 'DEP-16.index@replace') or diag($err);
if (!$rc)
{
	migrate("INSERT INTO reuse_index VALUES(2,3000000000)", 'DEP-16.index@progress');
	my $def = "SELECT pg_get_indexdef('old_index'::regclass)";
	is(target($def), source($def), 'DEP-16.index@object');
	is(target("SELECT id,v FROM reuse_index ORDER BY id"), "1|1\n2|3000000000", 'DEP-16.index@rows');
}

$sub->stop;
$pub->stop;
done_testing();
