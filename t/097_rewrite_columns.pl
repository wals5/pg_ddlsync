# Copyright (c) 2026, PostgreSQL Global Development Group

# Core checks the rewritten row only after adding all columns. A separate
# type change would round 1.5 to 2 before the cap exists.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $publication = 'CREATE PUBLICATION p_biz FOR ALL TABLES';
my $domain = 'CREATE DOMAIN allowance AS integer DEFAULT';
my $a = node('a', "$domain 4; $publication");
my $b = node('b', "$domain 1; $publication");
my $c = node('c', "$domain 0");
subscribe($a, $b, 'ab', undef, 'WITH (disable_on_error=true)');
subscribe($b, $c, 'bc', undef, 'WITH (disable_on_error=true)');
$a->safe_psql('postgres', q{
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')});

my $marker = 0;
my $type = 'ALTER qty TYPE integer';
my $add = 'ADD bonus allowance, ADD cap allowance';
for my $order (qw(type-first add-first))
{
	my $id = "MIX-24.$order";
	my $table = $order eq 'type-first' ? 'type_first' : 'add_first';
	my $actions = $order eq 'type-first' ? "$type, $add" : "$add, $type";
	++$marker;
	$a->safe_psql('postgres', qq{
CREATE TABLE $table(id int PRIMARY KEY, qty numeric);
ALTER TABLE $table ADD CONSTRAINT limit_qty CHECK (
    qty < 2 OR qty <= coalesce((to_jsonb($table.*)->>'cap')::int, 0));
SELECT ddlsync.register_table('$table');
INSERT INTO $table VALUES (1,1.5);
INSERT INTO payments VALUES ($marker)});
	check_payment($c, 'bc', $marker, "$id\@setup");

	++$marker;
	$a->safe_psql('postgres', qq{
BEGIN;
ALTER TABLE $table $actions;
INSERT INTO $table(id,qty) VALUES (2,3);
COMMIT;
UPDATE $table SET qty=4 WHERE id=2;
INSERT INTO payments VALUES ($marker)});
	is($a->safe_psql('postgres', qq{
SELECT count(*), count(*) FILTER (WHERE ddl_sql LIKE '%DROP DEFAULT')
FROM ddlsync.ddl_channel WHERE table_name='$table' AND op_type='ddl'}),
		'3|2', "$id\@events one rewrite followed by two resets");
	check_payment($b, 'ab', $marker, "$id\@progress-b");
	check_payment($c, 'bc', $marker, "$id\@progress-c");
	for my $node ($a, $b, $c)
	{
		my $name = $node->name;
		is($node->safe_psql('postgres', qq{
SELECT attname, atttypid::regtype, atthasdef FROM pg_attribute
WHERE attrelid='$table'::regclass AND attnum > 1 ORDER BY attnum}),
			"qty|integer|f\nbonus|allowance|f\ncap|allowance|f", "$id\@columns-$name");
		is($node->safe_psql('postgres', "TABLE $table ORDER BY id"),
			"1|2|4|4\n2|4|4|4", "$id\@rows-$name");
		my (undef, undef, $err) = $node->psql('postgres',
			"INSERT INTO $table VALUES (3,5,4,4)");
		like($err, qr/violates check constraint "limit_qty"/, "$id\@check-$name");
	}
}

$_->stop for ($c, $b, $a);
done_testing();
