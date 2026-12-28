# Only loaded by the coverage job. Child postgres processes inherit the
# current TAP script's profile directory, even during parallel prove runs.
if ($0 =~ m{(?:^|/)(\d+_\w+)\.pl$})
{
	$ENV{GCOV_PREFIX} .= "/$1";
}
1;
