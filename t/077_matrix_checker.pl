# Copyright (c) 2026, PostgreSQL Global Development Group

# An ID can still be present when an assertion on one node disappears.
use strict;
use warnings FATAL => 'all';
use Cwd qw(getcwd);
use File::Temp qw(tempdir);
use IPC::Run qw(run);
use PostgreSQL::Test::Utils ();
use Test::More;

my $root = getcwd();
my $work = tempdir(CLEANUP => 1);
chdir $work or die $!;
my $cases = <<'MATRIX';
| Outcome | Required observations |
| --- | --- |
| Sync | Rows agree. |

| ID | Priority | Action | Run | Checks | Expected result |
| --- | --- | --- | --- | --- | --- |
| SAMPLE-01 | P0 | Change | base | pub, sub | Both nodes agree. |
| SAMPLE-02 | P2 | Load | base | rows | Writes arrive. |

| ID | Priority | Action | live | undo | Checks | Expected result |
| --- | --- | --- | :---: | :---: | --- | --- |
| SAMPLE-03 | P2 | Alter | S | — | data | Existing rows agree. |
| ID | Priority | Action | Run | Checks | Expected result |
| SAMPLE-04 | P2 | Repair | pause, resume | rows<br>pause @blocked<br>resume @next | Resume once. |
MATRIX

sub check
{
	my ($extra, $expected, $name, $text) = @_;
	open my $matrix, '>', 'TEST_MATRIX.md' or die $!;
	print $matrix $text // $cases;
	close $matrix;
	open my $log, '>', 'regress_log_001_sample' or die $!;
	print $log "ok 1 - SAMPLE-01.base\@pub\n$extra\n";
	close $log;
	my ($out, $err);
	my $ok = run [$^X, "$root/tools/check_matrix.pl", '.'], '>', \$out, '2>', \$err;
	is($ok ? 1 : 0, $expected ? 0 : 1, $name) or diag($out, $err);
	like($out . $err, $expected, "$name diagnostic") if $expected;
}

local $ENV{PG_DDLSYNC_LOAD} = 0;
my $sub = 'ok 2 - SAMPLE-01.base@sub';
my $example = 0;
check($sub, undef, 'complete checks');
for my $line ('ok 2 - SAMPLE-01.base', 'not ok 2 - SAMPLE-01.base@sub',
	"$sub # SKIP", "$sub # TODO", "# $sub")
{
	check($line, qr/Missing observations: SAMPLE-01\.base\@sub/, "incomplete example " . ++$example);
}
check("$sub.unknown", qr/Unknown IDs/, 'unknown observation suffix');
check("$sub SAMPLE-01.base\@pub", qr/multiple observations/, 'two observations on one assertion');
check("$sub\nok 3 - SAMPLE-01.base\@sub", qr/Duplicate observations/, 'duplicate');
check("$sub\nok 3 - SAMPLE-01.base\@other", qr/Unknown IDs/, 'unexpected check');
check("$sub\n[12:00:00.010](0.001s) not ok 3 - wrong row", qr/failed TAP result/,
	'untagged failure after all observations');
check("$sub\nBail out! worker stopped", qr/failed TAP result/, 'aborted after all observations');
check("$sub\n" . <<'TAP', undef, 'diagnostics and TODO subtests do not fail a passing log');
# Bail out! in a diagnostic
# not ok 3 - quoted diagnostic
# Subtest: later
[12:00:00.010](0.001s)     not ok 1 - pending
    1..1
not ok 3 - later # TODO pending
TAP

# Test::More prints a subtest's directive only after the inner assertions.
my $nested = <<'TAP';
[12:00:00.010](0.001s) # Subtest: outer
[12:00:00.011](0.001s)     # Subtest: inner
[12:00:00.012](0.001s)         ok 1 - SAMPLE-01.base@sub
        1..1
    ok 1 - inner
    1..1
TAP
check($nested . 'ok 2 - outer', undef, 'passing nested observation');
my $missing = qr/Missing observations: SAMPLE-01\.base\@sub/;
for my $parent ('ok 2 - outer # TODO later', 'not ok 2 - outer # TODO later',
	'ok 2 - outer # SKIP unavailable', 'not ok 2 - outer')
{
	check($nested . $parent, $missing, 'discard observations under ' . $parent);
}
check(($nested =~ s/ok 1 - inner/ok 1 - inner # TODO later/r) . 'ok 2 - outer',
	$missing, 'passing outer subtest cannot restore a TODO observation');
check($nested, qr/unfinished subtest/, 'no evidence before the parent result');
check("    $sub", $missing, 'indented output outside a subtest is not evidence');
check("# Subtest: outer\n    ok 1 - unrelated\n    1..1\n$sub",
	$missing, 'a subtest summary cannot replace an assertion');

$ENV{PG_DDLSYNC_LOAD} = 1;
check($sub, qr/Missing IDs: SAMPLE-02\.base/, 'load coverage enabled');
my $load = "$sub\nok 3 - SAMPLE-02.base\@rows";
check($load, qr/Missing observations: SAMPLE-03\.live\@data/, 'missing grid observation');
$load .= "\nok 4 - SAMPLE-03.live\@data\nok 5 - SAMPLE-04.pause\@rows\nok 6 - SAMPLE-04.resume\@rows";
check($load, qr/Missing observations: SAMPLE-04\.pause\@blocked SAMPLE-04\.resume\@next/,
	'common checks do not replace case-specific observations');
$load .= "\nok 7 - SAMPLE-04.pause\@blocked\nok 8 - SAMPLE-04.resume\@next";
check($load, undef, 'grid and case-specific observations covered');
check("$load\nok 9 - SAMPLE-04.pause\@next", qr/Unknown IDs/, 'only valid for resume');
check("$load\n# Subtest: SAMPLE-04.pause\@rows", qr/subtest name/, 'a subtest is not an assertion');
check("$load\nok 9 - see SAMPLE-04.pause\@rows", qr/must start/, 'no incidental evidence in description');

# A malformed row must not silently reduce the number of required cases.
check($load, qr/missing checks for b/, 'incomplete matrix row',
	$cases . '| SAMPLE-05 | P1 | Test | a, b | a @rows | Missing b. |');
check($load, qr/SAMPLE-05: no cases/, 'empty Run list',
	$cases . '| SAMPLE-05 | P1 | Test | | rows | Empty. |');
check($load, qr/SAMPLE-05: no cases/, 'grid with no applicable stages', $cases . <<'GRID');
| ID | Priority | Action | live | undo | Checks | Expected result |
| SAMPLE-05 | P1 | Test | — | — | rows | Empty. |
GRID
check($load, qr/Invalid matrix ID/, 'mistyped ID inside a table',
	$cases . '| SAMPLE-o5 | P1 | Test | base | rows | Typo. |');
check($load, qr/Invalid matrix row/, 'empty row inside a table',
	$cases . '| | | | | | |');
my $row = '| SAMPLE-05 | P1 | Test | base | rows | New table. |';
check($load, qr/Invalid matrix row/, 'missing leading delimiter', $cases . substr($row, 1));
my $covered = "$load\nok 9 - SAMPLE-05.base\@rows";
check($covered, qr/Missing matrix header/, 'missing first header', "$row\n\n$cases");
check($covered, qr/Missing matrix header/, 'cannot reuse workflow columns across sections',
	"$cases\n### Another section\n\n$row");
check($covered, qr/Missing matrix header/, 'separator without a new header',
	"$cases| --- | --- | --- | --- | --- | --- |\n$row");
check($load, qr/Invalid matrix stage/, 'duplicate grid stages even if one is unused',
	$cases =~ s/live \| undo/live | live/r);
check($covered, qr/Invalid matrix header/, 'broken header next to another table',
	$cases . "| ID | Rank | Action | Run | Checks | Expected result |\n$row");
# Factor expansion and TAP generation must be independent. Omitting a
# combination from the test must not silently shrink the requirement.
my $pairs = $cases . <<'GRID';
| SAMPLE-05 | P0 | Change | check, index × float, array | before, after<br>index-float @unique | Verify the rebuild. |
GRID
my $evidence = $load;
my $i = 8;
for my $case (qw(check-float check-array index-float index-array))
{
	for my $key (qw(before after))
	{
		$evidence .= "\nok " . ++$i . " - SAMPLE-05.$case\@$key";
	}
}
check($evidence, qr/Missing observations: SAMPLE-05\.index-float\@unique/,
	'specific evidence for a generated combination', $pairs);
$evidence .= "\nok 17 - SAMPLE-05.index-float\@unique";
check($evidence, undef, 'complete two-factor grid', $pairs);
check($evidence =~ s/^ok .*index-array.*$//mgr,
	qr/Missing IDs: SAMPLE-05\.index-array/, 'missing pair', $pairs);
check($evidence, qr/Duplicate case/, 'overlapping factors',
	$pairs =~ s/check, index/check, index, index/r);
check($evidence, qr/Invalid key/, 'empty factor',
	$pairs =~ s/float, array/float, /r);
check($evidence, qr/Missing IDs: .*check-float-commit/, 'third dimension',
	$pairs =~ s/float, array .*?\| Verify/float, array × commit, abort | rows | Verify/r);

chdir $root or die $!;
done_testing();
