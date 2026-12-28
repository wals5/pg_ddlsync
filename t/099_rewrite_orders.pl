# Copyright (c) 2026, PostgreSQL Global Development Group

# Independent of the PG source scan in check.py. Use distinct columns for
# repeated actions and let the new expression see the final type of x.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $pub = node('pub', 'CREATE PUBLICATION p_biz FOR ALL TABLES');
my $sub = node('sub');
subscribe($pub, $sub, 'sales', undef, 'WITH (disable_on_error=true)');
my $a = $pub->background_psql('postgres');
my $b = $sub->background_psql('postgres');
$a->query_safe(q{
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments')});

my %actions = (
	type => ['ALTER x TYPE int', 'ALTER y TYPE int'],
	add => ['ADD a int GENERATED ALWAYS AS (x*10) STORED',
			'ADD b int GENERATED ALWAYS AS (y*10) STORED'],
	expr => ['ALTER g SET EXPRESSION AS (id+10)', 'ALTER h SET EXPRESSION AS (id+20)']);
my @orders;
for my $first (sort keys %actions)
{
	for my $second (sort keys %actions)
	{
		push @orders, [$first, $second];
		next if $first eq $second;
		my ($third) = grep { $_ ne $first && $_ ne $second } keys %actions;
		push @orders, [$first, $second, $third];
	}
}

my $marker = 0;
for my $order (@orders)
{
	my $case = 'MIX-25.' . join('-', @$order);
	my $table = 'rw_' . join('_', @$order);
	my %count = (type => 0, add => 0, expr => 0);
	my $sql = join(', ', map { $actions{$_}[$count{$_}++] } @$order);
	++$marker;
	$a->query_safe(qq{
CREATE TABLE $table(id int PRIMARY KEY, x numeric, y numeric,
    g int GENERATED ALWAYS AS (id) STORED, h int GENERATED ALWAYS AS (id) STORED);
SELECT ddlsync.register_table('$table');
INSERT INTO $table(id,x,y) VALUES (1,1.5,2.5);
ALTER TABLE $table $sql;
INSERT INTO $table(id,x,y) VALUES (2,4,6);
INSERT INTO payments VALUES ($marker)}, verbose => 0);
	check_payment($b, 'sales', $marker, "$case\@progress");

	my $x = $count{type} ? 2 : 1.5;
	my $y = $count{type} == 2 ? 3 : 2.5;
	my $g = $count{expr} ? 11 : 1;
	my $h = $count{expr} == 2 ? 21 : 1;
	my @old = (1, $x, $y, $g, $h);
	my @new = (2, 4, 6, $g + 1, $h + 1);
	push @old, $x * 10 if $count{add};
	push @new, 40 if $count{add};
	push @old, $y * 10 if $count{add} == 2;
	push @new, 60 if $count{add} == 2;
	my $expected = join('|', @old) . "\n" . join('|', @new);
	my $rows = "TABLE $table ORDER BY id";
	is($a->query_safe($rows, verbose => 0), $expected, "$case\@publisher");
	is($b->query_safe($rows, verbose => 0), $expected, "$case\@subscriber");
	my $definition = qq{
SELECT attname, atttypid::regtype, attgenerated, pg_get_expr(adbin,adrelid)
FROM pg_attribute LEFT JOIN pg_attrdef ON attrelid=adrelid AND attnum=adnum
WHERE attrelid='$table'::regclass AND attnum>0 ORDER BY attnum};
	is($b->query_safe($definition, verbose => 0), $a->query_safe($definition, verbose => 0),
		"$case\@definition");
}
$a->quit;
$b->quit;
$sub->stop;
$pub->stop;
done_testing();
