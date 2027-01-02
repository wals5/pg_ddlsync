# Copyright (c) 2026, PostgreSQL Global Development Group

# The subscriber must compute its own generated values.
use strict;
use warnings FATAL => 'all';
use Test::More;
use t::DDLSync qw(node subscribe wait_for_ddl);

my $stored = q{(publish_generated_columns = 'stored')};
my $pub = node('pub', "CREATE PUBLICATION p_biz FOR ALL TABLES WITH $stored");
my $sub = node('sub');
subscribe($pub, $sub, 'sub_generated');

sub reject
{
	my ($sql, $publication, $table, $label) = @_;
	my ($ret, $stdout, $stderr) = $pub->psql('postgres', $sql);
	isnt($ret, 0, "reject $sql")
	  or BAIL_OUT('incompatible generated column publication was accepted');
	like($stderr, qr/\Q$publication\E.*\Qpublic.$table\E.*total/,
		$label ? "$label\@error" : 'diagnostic identifies the publication, table and stored column');
}

my $formula = 'total int GENERATED ALWAYS AS (qty * 100) STORED';
$pub->safe_psql('postgres', qq{
CREATE TABLE invoice (id int PRIMARY KEY, qty int DEFAULT 1, $formula);
CREATE TABLE orders (id int PRIMARY KEY, qty int);
});
reject(q{SELECT ddlsync.register_table('invoice')}, 'p_biz', 'invoice', 'MIX-12.registration');
is($pub->safe_psql('postgres', q{
SELECT (SELECT count(*) FROM ddlsync.managed_tables),
       (SELECT count(*) FROM ddlsync.ddl_channel)}), '0|0',
	'MIX-12.registration@unchanged leaves no registration or event');

$pub->safe_psql('postgres', q{SELECT ddlsync.register_table('orders')});
my $alter = "ALTER TABLE orders ADD COLUMN $formula";
reject($alter, 'p_biz', 'orders', 'MIX-12.change-column');
is($pub->safe_psql('postgres', q{
SELECT (SELECT count(*) FROM pg_attribute
        WHERE attrelid = 'orders'::regclass AND attname = 'total'),
       (SELECT count(*) FROM ddlsync.ddl_channel WHERE op_type = 'ddl')}), '0|0',
	'MIX-12.change-column@unchanged rejects ADD COLUMN and leaves no column or event');

$pub->safe_psql('postgres', q{
ALTER PUBLICATION p_biz SET (publish_generated_columns = 'none');
SELECT ddlsync.register_table('invoice');
});
reject("ALTER PUBLICATION p_biz SET $stored", 'p_biz', 'invoice', 'MIX-12.change-publication');
is($pub->safe_psql('postgres', q{
SELECT pubgencols FROM pg_publication WHERE pubname = 'p_biz'}), 'n',
	'MIX-12.change-publication@unchanged rolls back the incompatible option');
reject("CREATE PUBLICATION p_other FOR TABLE invoice WITH $stored",
	'p_other', 'invoice');
$pub->safe_psql('postgres',
	"CREATE PUBLICATION p_except FOR ALL TABLES EXCEPT (TABLE invoice) WITH $stored");
reject('ALTER PUBLICATION p_except SET ALL TABLES', 'p_except', 'invoice');
$pub->safe_psql('postgres', 'DROP PUBLICATION p_except');
$pub->safe_psql('postgres', "CREATE PUBLICATION p_other WITH $stored");
reject('ALTER PUBLICATION p_other ADD TABLE invoice', 'p_other', 'invoice');
is($pub->safe_psql('postgres', q{
SELECT count(*) FROM pg_publication_tables WHERE pubname = 'p_other'}), '0',
	'MIX-12.change-publication@membership incompatible publication membership rolls back');

# An explicit column list overrides publish_generated_columns = 'none'.
$pub->safe_psql('postgres', 'CREATE PUBLICATION p_list');
for my $members ('invoice (id, qty, total)', 'invoice WHERE (qty > 0)')
{
	my ($ret, $out, $err) = $pub->psql('postgres',
		"ALTER PUBLICATION p_list ADD TABLE $members");
	isnt($ret, 0, "reject $members after registration");
	like($err, qr/p_list.*row filter or column list.*invoice/,
		'failed change identifies the publication and table');
}
is($pub->safe_psql('postgres', q{
SELECT count(*) FROM pg_publication_tables WHERE pubname = 'p_list'}), '0',
	'rejected column list and filter leave no membership');

$pub->safe_psql('postgres', $alter);
for my $table ('invoice', 'orders')
{
	my $label = $table eq 'invoice' ? 'MIX-12.registration' : 'MIX-12.change-column';
	$pub->safe_psql('postgres', "INSERT INTO $table (id, qty) VALUES (1, 3)");
	$pub->wait_for_catchup('sub_generated');
	is($sub->safe_psql('postgres', "SELECT total FROM $table"), '300',
		"$label\@insert $table computes its own generated value after insert");
	$pub->safe_psql('postgres', "UPDATE $table SET qty = 7 WHERE id = 1");
	$pub->wait_for_catchup('sub_generated');
	is($sub->safe_psql('postgres', "SELECT total FROM $table"), '700',
		"$label\@update $table recomputes the generated value after update");
}

$sub->stop;
$pub->stop;

# pgoutput compares the settings of publications combined in one stream
# even when a virtual column is never sent. A separate stream is independent.
my $a = node('source', qq{
CREATE PUBLICATION p_biz FOR ALL TABLES;
CREATE PUBLICATION second FOR ALL TABLES WITH $stored;
CREATE PUBLICATION extra WITH $stored;
CREATE PUBLICATION separate FOR ALL TABLES WITH $stored});
my $b = node('combined');
my $c = node('independent');
subscribe($a, $b, 'combined', 'p_ddl, p_biz, second, extra');
subscribe($a, $c, 'independent', 'p_ddl, separate');
my $virtual = 'total int GENERATED ALWAYS AS (qty * 2) VIRTUAL';
my $add = "ALTER TABLE orders ADD $virtual";
my $none = q{(publish_generated_columns = 'none')};
$a->safe_psql('postgres', qq{
CREATE TABLE invoice(id int PRIMARY KEY, qty int, $virtual);
CREATE TABLE orders(id int PRIMARY KEY, qty int);
SELECT ddlsync.register_table('orders');
INSERT INTO orders VALUES (1, 1)});
$a->wait_for_catchup('combined');

sub conflict
{
	my ($key, $ddl) = @_;
	my ($rc, undef, $err) = $a->psql('postgres',
		"\\set VERBOSITY verbose\nBEGIN; $ddl; ROLLBACK");
	ok($rc && $err =~ /0A000:.*publish_generated_columns.*combined/,
		"MIX-31.$key\@error") or diag($err || "accepted $ddl");
}

conflict('registration', "SELECT ddlsync.register_table('invoice')");
conflict('column', $add);
$a->safe_psql('postgres', "ALTER PUBLICATION p_biz SET $stored");
conflict('none', "$add; ALTER PUBLICATION second SET $none");
$a->safe_psql('postgres', qq{
ALTER PUBLICATION p_biz SET $none;
ALTER PUBLICATION second SET $none;
$add});
conflict('stored', "ALTER PUBLICATION second SET $stored");
conflict('membership', 'ALTER PUBLICATION extra ADD TABLE orders');

# Only a stream that sends row changes compares generated-column settings.
$a->safe_psql('postgres', q{
ALTER PUBLICATION p_biz SET (publish='truncate');
ALTER PUBLICATION second SET (publish='truncate', publish_generated_columns='stored')});
my $settings = q{SELECT pubname, pubinsert, pubgencols FROM pg_publication
WHERE pubname IN ('p_biz','second') ORDER BY pubname};
is($a->safe_psql('postgres', $settings), "p_biz|f|n\nsecond|f|s", 'MIX-32.truncate@settings');
my ($rc, undef, $err) = $a->psql('postgres',
	q{ALTER PUBLICATION second SET (publish='insert')});
ok($rc && $err =~ /publish_generated_columns.*combined/, 'MIX-32.insert@error') or diag $err;
$a->safe_psql('postgres', q{
ALTER PUBLICATION second SET (publish='insert', publish_generated_columns='none');
ALTER PUBLICATION p_biz SET (publish='insert')});
is($a->safe_psql('postgres', $settings), "p_biz|t|n\nsecond|t|n", 'MIX-32.insert@retry');

# Subscriptions follow names even while the publication is absent.
$a->safe_psql('postgres', qq{
ALTER PUBLICATION second SET ALL TABLES EXCEPT (TABLE orders);
DROP PUBLICATION extra;
CREATE PUBLICATION parked FOR TABLE orders WITH $stored});
conflict('rename', 'ALTER PUBLICATION parked RENAME TO extra');

# Either change alone is valid. After a rollback the waiter must succeed.
my %member = (add => 'ALTER PUBLICATION extra ADD TABLE orders',
	create => 'CREATE PUBLICATION extra FOR TABLE orders');
my $option = "ALTER PUBLICATION p_biz SET $stored";
my $catalog = q{SELECT pubgencols, EXISTS (SELECT FROM pg_publication_tables
WHERE pubname='extra' AND tablename='orders') FROM pg_publication WHERE pubname='p_biz'};
for my $op (sort keys %member)
{
	for my $first (qw(member option))
	{
		for my $end (qw(commit abort))
		{
			my $id = "CON-21.$op-$first-$end";
			$a->safe_psql('postgres', 'CREATE PUBLICATION extra') if $op eq 'add';
			my ($one, $two) = ($member{$op}, $option);
			($one, $two) = ($two, $one) if $first eq 'option';
			my $holder = $a->background_psql('postgres');
			my $other = $a->background_psql('postgres', on_error_stop => 0);
			my $pid = $holder->query_safe("BEGIN; $one; SELECT pg_backend_pid()");
			wait_for_ddl($a, $other, $id, $two, $pid);
			$holder->query_safe($end);
			my $result = $other->query(q{\echo :SQLSTATE :LAST_ERROR_MESSAGE});
			like($result, $end eq 'commit' ? qr/0A000 .*publish_generated_columns.*combined/
				: qr/^\s*00000\s*$/, "$id\@result");
			$_->quit for ($holder, $other);

			my $joined = ($first eq 'member') == ($end eq 'commit');
			is($a->safe_psql('postgres', $catalog), $joined ? 'n|t' : 's|f', "$id\@catalog");
			$a->safe_psql('postgres', "ALTER PUBLICATION p_biz SET $none; DROP PUBLICATION IF EXISTS extra");
		}
	}
}

$a->safe_psql('postgres', 'ALTER PUBLICATION second SET ALL TABLES');
$a->safe_psql('postgres', 'INSERT INTO orders VALUES (2, 2)');
for my $target ([$b, 'combined'], [$c, 'independent'])
{
	my ($node, $slot) = @$target;
	$a->wait_for_catchup($slot);
	is($node->safe_psql('postgres', 'TABLE orders ORDER BY id'), "1|1|2\n2|2|4",
		"MIX-31.$slot\@rows");
}
$_->stop for ($c, $b, $a);
done_testing();
