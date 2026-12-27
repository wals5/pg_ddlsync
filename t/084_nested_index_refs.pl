# Copyright (c) 2026, PostgreSQL Global Development Group

# A nested regclass literal is resolved when the expression is installed.
# Reusing a name can bind it to the wrong index without an apply error.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe check_payment);

my $types = q{
CREATE TYPE pointer AS (ref regclass);
CREATE TYPE idx_span AS RANGE (subtype=regclass, multirange_type_name=idx_spans)};
my $a = node('pub', "$types; CREATE PUBLICATION p_biz FOR ALL TABLES");
my $b = node('sub', $types);
sub source { return $a->safe_psql('postgres', shift); }
sub target { return $b->safe_psql('postgres', shift); }
subscribe($a, $b, 'nested', undef, 'WITH (disable_on_error=true)');

my $events = 'SELECT count(*) FROM ddlsync.ddl_channel';
my $schema = "\\set table public.parcels\n\\i tools/schema.sql";
sub rejected
{
	my ($key, $sql, $index) = @_;
	my $label = "DEP-13.$key";
	my $before = source($events);
	my $original = source($schema);
	my ($rc, undef, $err) = $a->psql('postgres', "\\set VERBOSITY verbose\n$sql");
	ok($rc && $err =~ /0A000:.*column expression references index "\Q$index\E"/,
		"$label\@error") or diag($err || "accepted $sql");
	is(source($events), $before, "$label\@events") or BAIL_OUT("published $sql");
	is(source($schema), $original, "$label\@unchanged");
}

source(q{
CREATE TABLE parcels(id int PRIMARY KEY, code int, doc pointer,
    calc pointer GENERATED ALWAYS AS ('(pg_class)'::pointer) STORED);
CREATE UNIQUE INDEX before_idx ON parcels(code);
CREATE UNIQUE INDEX after_idx ON parcels(id);
ALTER TABLE parcels ALTER doc SET DEFAULT '(before_idx)'::pointer});
rejected('bootstrap', q{SELECT ddlsync.register_table('parcels')}, 'before_idx');
is(source(q{SELECT count(*) FROM ddlsync.managed_tables WHERE relid='parcels'::regclass}),
	'0', 'DEP-13.bootstrap@registry no partial registration');
source(q{
ALTER TABLE parcels ALTER doc DROP DEFAULT;
SELECT ddlsync.register_table('parcels');
CREATE TABLE payments(id int PRIMARY KEY);
SELECT ddlsync.register_table('payments');
INSERT INTO parcels(id,code) VALUES (1,11);
INSERT INTO payments VALUES (1)});
check_payment($b, 'nested', 1);

my $domain = q{CREATE DOMAIN pointed AS pointer DEFAULT '(before_idx)'::pointer};
source($domain);
target($domain);
# On A, before_idx becomes after_idx. Resolving the final name before
# attachment on B would instead select the index about to become reserve.
my $attach = q{ADD CONSTRAINT reserve UNIQUE USING INDEX after_idx,
    ADD CONSTRAINT after_idx UNIQUE USING INDEX before_idx};
for my $case (
	['default', q{ADD d pointer DEFAULT '(before_idx)'::pointer}],
	['generated', q{ADD d pointer GENERATED ALWAYS AS ('(before_idx)'::pointer) STORED}],
	['replace', q{ALTER calc SET EXPRESSION AS ('(before_idx)'::pointer)}],
	['domain', 'ADD d pointed'],
	['array', q{ADD d pointer[] DEFAULT '{NULL,"(parcels_pkey)","(before_idx)"}'}],
	['range', q{ADD d idx_span DEFAULT '(,before_idx]'}],
	['multirange', q{ADD d idx_spans DEFAULT '{[before_idx,)}'}])
{
	my ($key, $action) = @$case;
	rejected($key, "ALTER TABLE parcels $action, $attach", 'after_idx');
}

# An unrelated reference is already valid. Install dependent expressions
# in the next statement of the same transaction, after the name is free.
source(qq{
BEGIN;
ALTER TABLE parcels ADD stable pointer DEFAULT '(parcels_pkey)', $attach;
ALTER TABLE parcels ADD d pointed, ALTER doc SET DEFAULT '(after_idx)',
    ALTER calc SET EXPRESSION AS ('(after_idx)'::pointer);
INSERT INTO parcels(id,code) VALUES (2,22);
INSERT INTO payments VALUES (2);
COMMIT});
check_payment($b, 'nested', 2, 'DEP-13.ordered@progress');
is(target($schema), source($schema), 'DEP-13.ordered@schema both indexes and expressions agree');
my $refs = q{id, (stable).ref, (d).ref, (doc).ref, (calc).ref};
for my $node ($a, $b)
{
	is($node->safe_psql('postgres', "SELECT $refs FROM parcels ORDER BY id"),
		"1|parcels_pkey|after_idx||after_idx\n2|parcels_pkey|after_idx|after_idx|after_idx",
		'DEP-13.ordered@rows-' . $node->name);
}
is(target("BEGIN; INSERT INTO parcels(id,code) VALUES (3,33) RETURNING $refs; ROLLBACK"),
	'3|parcels_pkey|after_idx|after_idx|after_idx',
	'DEP-13.ordered@local subscriber defaults resolve the new name');

$b->stop;
$a->stop;
done_testing();
