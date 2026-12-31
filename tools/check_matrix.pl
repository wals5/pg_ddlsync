# Copyright (c) 2026, PostgreSQL Global Development Group

# Run from the extension root after a successful full "make check".
# Require an independent passing TAP assertion for every named observation.
use strict;
use warnings FATAL => 'all';
use utf8;

my $logdir = shift // 'tmp_check/log';
my $index = shift;
my (%rows, %priority, %seen, %checks, %witness);
my @stages;
my $header;

open my $matrix, '<:encoding(UTF-8)', 'TEST_MATRIX.md' or die "TEST_MATRIX.md: $!";
while (<$matrix>)
{
	# Only a header in the current Markdown table defines the case columns.
	if (!/^\s*\|/)
	{
		die "Invalid matrix row at line $.\n"
		  if /^\s*(?:ID|[A-Z]+-\d+)\s*\|/ || ($header && /\|\s*P\d+\s*\|/);
		undef $header;
		next;
	}
	if (/^\s*\|(?:\s*:?-+:?\s*\|)+\s*$/)
	{
		undef $header if $header && $. != $header + 1;
		next;
	}
	my (undef, $row, $level, undef, @cells) = split /\s*\|\s*/;
	next unless $header || ($row // '') =~ /^(?:ID|[A-Z]+-\d+)$/
	  || ($level // '') =~ /^(?:Priority|P\d+)$/;
	die "Invalid matrix row at line $.\n" unless @cells >= 3;
	pop @cells;  # Expected result
	if ($row eq 'ID')
	{
		die "Invalid matrix header at line $.\n" unless $level eq 'Priority';
		die "Missing Checks column\n" unless pop(@cells) eq 'Checks';
		@stages = @cells == 1 && $cells[0] eq 'Run' ? () : @cells;
		my %names;
		for my $stage (@stages)
		{
			die "Invalid matrix stage at line $.: $stage\n"
			  unless $stage =~ /^[a-z][a-z0-9-]*$/ && !$names{$stage}++;
		}
		$header = $.;
		next;
	}
	die "Missing matrix header for $row at line $.\n" unless $header;
	die "Invalid matrix ID at line $.: $row\n" unless $row =~ /^[A-Z]+-\d+$/;
	die "Duplicate matrix row $row\n" if $rows{$row}++;
	die "Invalid priority for $row\n" unless $level =~ /^P[012]$/;
	my $required = pop @cells;
	die "$row: wrong number of columns\n" unless @cells == (@stages || 1);
	my @keys;
	if (@stages)
	{
		for my $i (0 .. $#stages)
		{
			next if $cells[$i] eq '—';
			die "$row: unknown outcome $cells[$i]\n" unless $cells[$i] =~ /^[SRLU]$/;
			push @keys, $stages[$i];
		}
	}
	else
	{
		# Keep this product independent of the loops generating TAP inputs.
		@keys = ('') if length $cells[0];
		for my $axis (split /\s*×\s*/, $cells[0], -1)
		{
			my @parts = split /,\s*/, $axis, -1;
			die "Invalid key for $row: $axis\n"
			  if !@parts || grep { !/^[a-z][a-z0-9-]*$/ } @parts;
			my @product;
			for my $prefix (@keys)
			{
				push @product, map { length $prefix ? "$prefix-$_" : $_ } @parts;
			}
			@keys = @product;
		}
	}
	die "$row: no cases defined\n" unless @keys;
	for my $key (@keys)
	{
		die "Invalid key for $row: $key\n" unless $key =~ /^[a-z][a-z0-9-]*$/;
		my $id = "$row.$key";
		die "Duplicate case $id\n" if exists $priority{$id};
		$priority{$id} = $level;
	}

	# A line of unqualified checks applies to every case. A prefix before
	# the @ limits the line to the listed keys (e.g. "live, undo @rows").
	my %remaining = map { $_ => 1 } @keys;
	for my $line (split /<br>/, $required)
	{
		my @targets = @keys;
		@targets = split /,\s*/, $1 if $line =~ s/^(.+) \@//;
		for my $key (@targets)
		{
			my $id = "$row.$key";
			die "Unknown case $id\n" unless exists $priority{$id};
			for my $check (split /,\s*/, $line)
			{
				die "Invalid check for $row: $check\n" unless $check =~ /^[a-z][a-z0-9-]*$/;
				my $name = "$id\@$check";
				die "Duplicate check $name\n" if exists $checks{$name};
				$checks{$name} = $id;
				delete $remaining{$key};
			}
		}
	}
	die "$row: missing checks for " . join(', ', sort keys %remaining) . "\n" if %remaining;
}
close $matrix;
die "No cases found in TEST_MATRIX.md\n" unless %priority;

my $failed = 0;
opendir my $dir, $logdir or die "$logdir: $! (run the full TAP suite first)\n";
for my $file (grep { /^regress_log_\d+/ } readdir $dir)
{
	open my $log, '<', "$logdir/$file" or die "$file: $!";
	my (@labels, @subtests);
	while (<$log>)
	{
		# An indented failure may belong to a TODO subtest. Its top-level
		# result determines whether the test failed.
		s/^\[[^]]+\]\([^)]+\) //;
		if (/^Bail out!/i || (/^not ok \d+\b/ && !/#\s*TODO\b/i))
		{
			print "$file: failed TAP result: $_";
			$failed = 1;
		}
		# Test::More indents children by four spaces. A parent's TODO or
		# SKIP only appears on its closing result, so keep a rollback point.
		die "$file: a subtest name cannot verify an observation\n"
		  if /^\s*# Subtest: [A-Z]+-\d+\.[a-z0-9-]+\@/;
		if (/^( *)# Subtest: / && length($1) == 4 * @subtests)
		{
			push @subtests, scalar @labels;
			next;
		}
		next unless /^( *)(not )?ok \d+\b(.*)/;
		my ($indent, $passed, $tail) = (length($1), !$2, $3);
		$passed = 0 if $tail =~ /#\s*(?:SKIP|TODO)\b/i;
		if (@subtests && $indent == 4 * (@subtests - 1))
		{
			my $start = pop @subtests;
			splice @labels, $start unless $passed;
			next;
		}
		push @labels, $1 if $passed && $indent == 4 * @subtests && $tail =~ /^ - (.*)/;
	}
	close $log;
	die "$file: unfinished subtest\n" if @subtests;
	for my $label (@labels)
	{
		my $named = 0;
		while ($label =~ /\b([A-Z]+-\d+\.[a-z0-9-]+)\b(\@\S*)?/g)
		{
			my ($id, $check) = ($1, $2);
			$seen{$id} = 1;
			next unless defined $check;
			die "$file: multiple observations on one assertion: $label\n" if $named++;
			die "$file: observation must start its assertion: $label\n" if $-[0];
			$seen{"$id$check"}++;
			$witness{"$id$check"} = $file if defined $index;
		}
	}
}
closedir $dir;
die "No matrix IDs found in $logdir\n" unless %seen;

my @unknown = sort grep { !exists $priority{$_} && !exists $checks{$_} } keys %seen;
my $load = $ENV{PG_DDLSYNC_LOAD};
my @required = grep { $load || $priority{$_} ne 'P2' } keys %priority;
my @evidence = grep { $load || $priority{$checks{$_}} ne 'P2' } keys %checks;
my @missing_checks = sort grep { !$seen{$_} } @evidence;
my @duplicate = sort grep { ($seen{$_} // 0) > 1 } keys %checks;
my %incomplete = map { $checks{$_} => 1 } (@missing_checks, @duplicate);
my @missing = sort grep { !$seen{$_} || $incomplete{$_} } @required;
my $levels = $load ? 'P0, P1 and P2' : 'P0 and P1';
printf "%d/%d $levels cases observed in passing TAP results\n",
  scalar(@required) - scalar(@missing), scalar @required;
printf "%d/%d required observations present\n",
  scalar(@evidence) - scalar(@missing_checks), scalar @evidence if @evidence;
print "Missing observations: @missing_checks\n" if @missing_checks;
print "Duplicate observations: @duplicate\n" if @duplicate;
print "Unknown IDs: @unknown\n" if @unknown;
print "Missing IDs: @missing\n" if @missing;
exit 1 if $failed || @unknown || @missing || @duplicate;

# The optional index is consumed by the per-script GCC profile check.
if (defined $index)
{
	open my $out, '>', $index or die "$index: $!";
	print $out "$_\t$witness{$_}\n" for sort keys %witness;
	close $out or die "$index: $!";
}
