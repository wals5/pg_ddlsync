# Copyright (c) 2026, PostgreSQL Global Development Group

# Derive the family from PostgreSQL. Adding a type requires a value that
# actually changes with the output setting, even before testing a migration.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
sub source { $pub->safe_psql('postgres', shift); }
sub target { $sub->safe_psql('postgres', shift); }
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');
source(q{CREATE TABLE payments(id int PRIMARY KEY); SELECT ddlsync.register_table('payments')});

my $near = '0.9999999999999999';
my $pair = "($near,0),(0,1)";
my %sample = (
	float4 => '0.99999994', float8 => $near, point => "($near,0)",
	lseg => "[$pair]", path => "[$pair]", box => $pair,
	polygon => "($pair,(0,0))", line => "{$near,-1,0}", circle => "<(0,0),$near>");
my @types = split /\n/, source(q{
SELECT typname FROM pg_type
WHERE typnamespace = 'pg_catalog'::regnamespace
  AND (typcategory = 'G' OR typoutput IN ('float4out'::regproc, 'float8out'::regproc))
ORDER BY typname COLLATE "C"});
is_deeply(\@types, [sort keys %sample], 'every geometric and floating output type has a witness');

my $marker = 0;
for my $type (@types)
{
	for my $shape (qw(scalar array))
	{
		my $value = $sample{$type};
		my $literal = $shape eq 'scalar' ? "'$value'::$type" : qq{'{"$value"}'::${type}[]};
		my ($exact, $rounded) = split /\n/, source(qq{
SET extra_float_digits=3; SELECT ($literal)::text;
SET extra_float_digits=0; SELECT ($literal)::text});
		isnt($exact, $rounded, "$type $shape has a measurable precision loss");

		for my $action (qw(type expression))
		{
			my $id = "DEP-17.$type-$shape-$action";
			my $table = 'prices_' . ++$marker;
			my $rule = "limit_$marker";
			my $alter = "ALTER TABLE $table ALTER g " .
			  ($action eq 'type' ? 'TYPE bigint' : 'SET EXPRESSION AS (x*2)');
			# Rounding the literal during reconstruction makes x=1 pass.
			source(qq{
CREATE TABLE $table(id int PRIMARY KEY, x int, g int GENERATED ALWAYS AS (x) STORED,
  CONSTRAINT $rule CHECK(g<=0 OR ($literal)::text='$rounded'));
SELECT ddlsync.register_table('$table');
INSERT INTO $table VALUES(1,0)});
			my $state = qq{SELECT oid, pg_typeof(g), g, (SELECT count(*) FROM ddlsync.ddl_channel)
FROM pg_constraint, $table WHERE conrelid='$table'::regclass AND conname='$rule'};
			my $before = source($state);
			my ($rc, undef, $err) = $pub->psql('postgres',
				"\\set VERBOSITY verbose\nSET extra_float_digits=0; $alter");
			ok($rc && $err =~ /0A000:.*$rule.*extra_float_digits/, "$id\@error") or diag($err);
			is(source($state), $before, "$id\@atomic");
			next unless $rc;

			source("SET extra_float_digits=3; $alter");
			($rc, undef, $err) = $pub->psql('postgres',
				"\\set VERBOSITY verbose\nSET extra_float_digits=3; INSERT INTO $table VALUES(2,1)");
			ok($rc && $err =~ /23514:.*$rule/, "$id\@boundary") or diag($err);
			source("INSERT INTO $table VALUES(3,-1); INSERT INTO payments VALUES($marker)");
			check_payment($sub, 'sales', $marker, "$id\@progress");
			my $definition = qq{SET extra_float_digits=3; SELECT pg_get_constraintdef(oid)
FROM pg_constraint WHERE conrelid='$table'::regclass AND conname='$rule'};
			is(target($definition), source($definition), "$id\@definition");
			my $result = $action eq 'type' ? "1|0|bigint\n3|-1|bigint" : "1|0|integer\n3|-2|integer";
			is(target("SELECT id,g,pg_typeof(g) FROM $table ORDER BY id"),
				$result, "$id\@rows");
		}
	}
}
$sub->stop;
$pub->stop;
done_testing();
