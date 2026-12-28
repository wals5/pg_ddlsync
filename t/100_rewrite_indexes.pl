# Copyright (c) 2026, PostgreSQL Global Development Group

# The two index keys start at 5 and 6. Each action alone closes the gap
# by one, but each pair leaves distinct keys in the opposite order.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe wait_payment);

my $score = q{
CREATE FUNCTION row_score(r anyelement) RETURNS integer LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE j jsonb := to_jsonb(r);
BEGIN
    RETURN 2 * (j->>'qty')::numeric + (j->>'gen')::int
        + coalesce((j->>'a')::int, 0) + coalesce((j->>'b')::int, 0);
END $$};
my $pub = node('pub', "$score; CREATE PUBLICATION p_biz FOR ALL TABLES");
my $sub = node('sub', $score);
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');
$pub->safe_psql('postgres', q{
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')});

my $add = 'ADD a int GENERATED ALWAYS AS (3-id) STORED';
my $other = 'ADD b int GENERATED ALWAYS AS (4-id) STORED';
my $type = 'ALTER qty TYPE integer';
my $set = 'ALTER gen SET EXPRESSION AS (id)';
my $marker = 0;
CASE:
for my $case (
	['add-add', $add, $other, 'a,b,', "1|1.5|2|2|3|10\n2|1|4|1|2|9\n3|4|6|0|1|15"],
	['add-expression', $add, $set, 'a,', "1|1.5|1|2|6\n2|1|2|1|5\n3|4|3|0|11"],
	['type-expression', $type, $set, '', "1|2|1|5\n2|1|2|4\n3|4|3|11"])
{
	my ($key, $first, $second, $columns, $expected) = @$case;
	for my $order (qw(forward reverse))
	{
		my $id = "MIX-26.$key-$order";
		my $actions = $order eq 'forward' ? "$first, $second" : "$second, $first";
		my $table = 'orders_' . ++$marker;
		my $index = "score_$marker";
		$pub->safe_psql('postgres', qq{
CREATE TABLE $table(id int PRIMARY KEY, qty numeric, gen int GENERATED ALWAYS AS (id*2) STORED);
SELECT ddlsync.register_table('$table');
CREATE UNIQUE INDEX $index ON $table(row_score($table.*));
INSERT INTO $table VALUES (1,1.5),(2,1);
INSERT INTO payments VALUES ($marker)});
		is(wait_payment($sub, 'sales', $marker, 30), 'arrived', "$id\@before") or last CASE;

		++$marker;
		$pub->safe_psql('postgres', qq{
ALTER TABLE $table $actions;
INSERT INTO $table(id,qty) VALUES (3,3);
UPDATE $table SET qty=4 WHERE id=3;
INSERT INTO payments VALUES ($marker)});
		is(wait_payment($sub, 'sales', $marker, 30), 'arrived', "$id\@progress") or last CASE;

		my $rows = "SELECT id,qty,gen,$columns row_score($table.*) FROM $table ORDER BY id";
		# Match row 2's score with a different primary key.
		my $qty = $key eq 'type-expression' ? 0 : 1;
		for my $node ($pub, $sub)
		{
			my $name = $node->name;
			is($node->safe_psql('postgres', $rows), $expected, "$id\@rows-$name");
			my (undef, undef, $err) = $node->psql('postgres',
				"BEGIN; INSERT INTO $table(id,qty) VALUES (4,$qty); ROLLBACK");
			like($err, qr/duplicate key value violates unique constraint "$index"/,
				"$id\@duplicate-$name");
		}
	}
}

$sub->stop;
$pub->stop;
done_testing();
