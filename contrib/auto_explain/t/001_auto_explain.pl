
# Copyright (c) 2021-2025, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# Runs the specified query and returns the emitted server log.
# params is an optional hash mapping GUC names to values;
# any such settings are transmitted to the backend via PGOPTIONS.
sub query_log
{
	my ($node, $sql, $params) = @_;
	$params ||= {};

	local $ENV{PGOPTIONS} = join " ",
	  map { "-c $_=$params->{$_}" } keys %$params;

	my $log = $node->logfile();
	my $offset = -s $log;

	$node->safe_psql("postgres", $sql);

	return slurp_file($log, $offset);
}

my $node = PostgreSQL::Test::Cluster->new('main');
$node->init(auth_extra => [ '--create-role' => 'regress_user1' ]);
$node->append_conf('postgresql.conf',
	"session_preload_libraries = 'auto_explain'");
$node->append_conf('postgresql.conf', "auto_explain.log_min_duration = 0");
$node->append_conf('postgresql.conf', "auto_explain.log_analyze = on");
$node->start;

# Simple query.
my $log_contents = query_log($node, "SELECT * FROM pg_class;");

like(
	$log_contents,
	qr/Query Text: SELECT \* FROM pg_class;/,
	"query text logged, text mode");

unlike(
	$log_contents,
	qr/Query Parameters:/,
	"no query parameters logged when none, text mode");

like(
	$log_contents,
	qr/Seq Scan on pg_class/,
	"sequential scan logged, text mode");

# Prepared query.
$log_contents = query_log($node,
	q{PREPARE get_proc(name) AS SELECT * FROM pg_proc WHERE proname = $1; EXECUTE get_proc('int4pl');}
);

like(
	$log_contents,
	qr/Query Text: PREPARE get_proc\(name\) AS SELECT \* FROM pg_proc WHERE proname = \$1;/,
	"prepared query text logged, text mode");

like(
	$log_contents,
	qr/Query Parameters: \$1 = 'int4pl'/,
	"query parameters logged, text mode");

like(
	$log_contents,
	qr/Index Scan using pg_proc_proname_args_nsp_index on pg_proc/,
	"index scan logged, text mode");


# Prepared query with truncated parameters.
$log_contents = query_log(
	$node,
	q{PREPARE get_type(name) AS SELECT * FROM pg_type WHERE typname = $1; EXECUTE get_type('float8');},
	{ "auto_explain.log_parameter_max_length" => 3 });

like(
	$log_contents,
	qr/Query Text: PREPARE get_type\(name\) AS SELECT \* FROM pg_type WHERE typname = \$1;/,
	"prepared query text logged, text mode");

like(
	$log_contents,
	qr/Query Parameters: \$1 = 'flo\.\.\.'/,
	"query parameters truncated, text mode");

# Prepared query with parameter logging disabled.
$log_contents = query_log(
	$node,
	q{PREPARE get_type(name) AS SELECT * FROM pg_type WHERE typname = $1; EXECUTE get_type('float8');},
	{ "auto_explain.log_parameter_max_length" => 0 });

like(
	$log_contents,
	qr/Query Text: PREPARE get_type\(name\) AS SELECT \* FROM pg_type WHERE typname = \$1;/,
	"prepared query text logged, text mode");

unlike(
	$log_contents,
	qr/Query Parameters:/,
	"query parameters not logged when disabled, text mode");

# Query Identifier.
# Logging enabled.
$log_contents = query_log(
	$node,
	"SELECT * FROM pg_class;",
	{
		"auto_explain.log_verbose" => "on",
		"compute_query_id" => "on"
	});

like(
	$log_contents,
	qr/Query Identifier:/,
	"query identifier logged with compute_query_id=on, text mode");

# Logging disabled.
$log_contents = query_log(
	$node,
	"SELECT * FROM pg_class;",
	{
		"auto_explain.log_verbose" => "on",
		"compute_query_id" => "regress"
	});

unlike(
	$log_contents,
	qr/Query Identifier:/,
	"query identifier not logged with compute_query_id=regress, text mode");

# JSON format.
$log_contents = query_log(
	$node,
	"SELECT * FROM pg_class;",
	{ "auto_explain.log_format" => "json" });

like(
	$log_contents,
	qr/"Query Text": "SELECT \* FROM pg_class;"/,
	"query text logged, json mode");

unlike(
	$log_contents,
	qr/"Query Parameters":/,
	"query parameters not logged when none, json mode");

like(
	$log_contents,
	qr/"Node Type": "Seq Scan"[^}]*"Relation Name": "pg_class"/s,
	"sequential scan logged, json mode");

# Prepared query in JSON format.
$log_contents = query_log(
	$node,
	q{PREPARE get_class(name) AS SELECT * FROM pg_class WHERE relname = $1; EXECUTE get_class('pg_class');},
	{ "auto_explain.log_format" => "json" });

like(
	$log_contents,
	qr/"Query Text": "PREPARE get_class\(name\) AS SELECT \* FROM pg_class WHERE relname = \$1;"/,
	"prepared query text logged, json mode");

like(
	$log_contents,
	qr/"Node Type": "Index Scan"[^}]*"Index Name": "pg_class_relname_nsp_index"/s,
	"index scan logged, json mode");

# Secrets in the query text are masked.  psql's "\;" sends several statements
# as one message, so the logged SELECT's query text holds the other statements
# too.  Each case: SQL, expected query text, the secret that must not appear.
# Core statement logging (log_statement = all in test clusters, STATEMENT
# lines of errors) is not auto_explain's and would show the secrets; turn it
# off so that the checks see only what auto_explain logs.
my %no_core_log = (log_statement => 'none', log_min_error_statement => 'panic');
$node->safe_psql(
	"postgres", q{
CREATE ROLE regress_pw_role;
CREATE TABLE regress_accounts (name text, password text);
CREATE FOREIGN DATA WRAPPER regress_fdw;
CREATE SERVER regress_srv FOREIGN DATA WRAPPER regress_fdw;
});

my @secret_cases = (
	[
		q{ALTER ROLE regress_pw_role ENCRYPTED PASSWORD 'pw01' VALID UNTIL 'infinity'\; SELECT 1;},
		q{ALTER ROLE regress_pw_role ENCRYPTED PASSWORD '*****' VALID UNTIL 'infinity'; SELECT 1;},
		'pw01'
	],
	[
		q{alter role regress_pw_role password /* note */ $q$pw02$q$\; SELECT 1;},
		q{alter role regress_pw_role password /* note */ '*****'; SELECT 1;},
		'pw02'
	],
	[
		q{ALTER ROLE regress_pw_role PASSWORD E'pw\'03'\; SELECT 1;},
		q{ALTER ROLE regress_pw_role PASSWORD '*****'; SELECT 1;},
		q{pw\'03}
	],
	[
		q{ALTER ROLE regress_pw_role PASSWORD U&'pw\0030\0034'\; SELECT 1;},
		q{ALTER ROLE regress_pw_role PASSWORD '*****'; SELECT 1;},
		q{pw\0030}
	],
	[
		q{CREATE USER MAPPING FOR regress_pw_role SERVER regress_srv OPTIONS (user 'u05', password 'pw05')\; SELECT 1;},
		q{CREATE USER MAPPING FOR regress_pw_role SERVER regress_srv OPTIONS (user 'u05', password '*****'); SELECT 1;},
		'pw05'
	],
	[
		q{UPDATE regress_accounts SET password = N'pw06' WHERE name = 'bob';},
		q{UPDATE regress_accounts SET password = N'*****' WHERE name = 'bob';},
		'pw06'
	],
	[
		q{SELECT 'host=db1 password=pw07 dbname=app' AS conninfo, 'postgresql://app:pw08@db2/app' AS uri;},
		q{SELECT '*****' AS conninfo, '*****' AS uri;},
		'pw0'
	],
	[
		q{DO $$BEGIN EXECUTE 'ALTER ROLE regress_pw_role PASSWORD ''pw09'''; END$$\; SELECT 1;},
		q{DO '*****'; SELECT 1;},
		'pw09'
	],
	# The word appears but holds nothing to mask: the text is unchanged.
	[
		q{SELECT count(*) FROM pg_authid WHERE rolpassword IS NULL AND 'https://example.com/a@b' <> '';},
		q{SELECT count(*) FROM pg_authid WHERE rolpassword IS NULL AND 'https://example.com/a@b' <> '';},
		'*****'
	]);

foreach my $case (@secret_cases)
{
	my ($sql, $expected, $secret) = @$case;

	$log_contents = query_log($node, $sql, \%no_core_log);
	like($log_contents, qr/Query Text: \Q$expected\E\n/,
		"query text masked, text mode: $sql");
	unlike($log_contents, qr/\Q$secret\E/,
		"secret not in log, text mode: $sql");
}

$log_contents = query_log(
	$node,
	q{ALTER ROLE regress_pw_role PASSWORD 'pw10'\; SELECT 1;},
	{ %no_core_log, "auto_explain.log_format" => "json" });

like(
	$log_contents,
	qr/"Query Text": "ALTER ROLE regress_pw_role PASSWORD '\*\*\*\*\*'; SELECT 1;"/,
	"query text masked, json mode");
unlike($log_contents, qr/pw10/, "secret not in log, json mode");

# The message is canceled after the role statement: the role is never
# changed, but the plan of "SELECT 1" was logged before the cancel.
{
	local $ENV{PGOPTIONS} = "-c statement_timeout=100ms "
	  . join(" ", map { "-c $_=$no_core_log{$_}" } keys %no_core_log);
	my $offset = -s $node->logfile();
	my ($ret, $stdout, $stderr) = $node->psql("postgres",
		q{SELECT 1 AS a\; ALTER ROLE regress_pw_role PASSWORD 'pw11'\; SELECT pg_sleep(10);}
	);
	$log_contents = slurp_file($node->logfile(), $offset);

	like($stderr, qr/canceling statement due to statement timeout/,
		"message canceled");
	like(
		$log_contents,
		qr/Query Text: SELECT 1 AS a; ALTER ROLE regress_pw_role PASSWORD '\*\*\*\*\*'; SELECT pg_sleep\(10\);/,
		"query text masked in a canceled message");
	unlike($log_contents, qr/pw11/, "secret not in log, canceled message");
}

# If the lexer rejects the text, the whole text is hidden and the query still
# succeeds.  Here the text is parsed with standard_conforming_strings off, but
# the SET in the same message turns it on before the SELECT is logged.
{
	local $ENV{PGOPTIONS} =
	  join(" ", map { "-c $_=$no_core_log{$_}" } keys %no_core_log);
	my $offset = -s $node->logfile();
	my $output = $node->safe_psql(
		"postgres", q{
SET standard_conforming_strings = off;
SET standard_conforming_strings = on\; SELECT 'pw12\'' AS password;
});
	$log_contents = slurp_file($node->logfile(), $offset);

	is($output, "pw12'", "query succeeds when its text cannot be lexed");
	like($log_contents, qr/Query Text: \*\*\*\*\*\n/,
		"query text hidden when it cannot be lexed");
	unlike($log_contents, qr/pw12/, "secret not in log, text not lexed");
}

$node->safe_psql(
	"postgres", q{
DROP USER MAPPING FOR regress_pw_role SERVER regress_srv;
DROP SERVER regress_srv;
DROP FOREIGN DATA WRAPPER regress_fdw;
DROP TABLE regress_accounts;
DROP ROLE regress_pw_role;
});

# Check that PGC_SUSET parameters can be set by non-superuser if granted,
# otherwise not

$node->safe_psql(
	"postgres", q{
CREATE USER regress_user1;
GRANT SET ON PARAMETER auto_explain.log_format TO regress_user1;
});

{
	local $ENV{PGUSER} = "regress_user1";

	$log_contents = query_log(
		$node,
		"SELECT * FROM pg_database;",
		{ "auto_explain.log_format" => "json" });

	like(
		$log_contents,
		qr/"Query Text": "SELECT \* FROM pg_database;"/,
		"query text logged, json mode selected by non-superuser");

	$log_contents = query_log(
		$node,
		"SELECT * FROM pg_database;",
		{ "auto_explain.log_level" => "log" });

	like(
		$log_contents,
		qr/WARNING: ( 42501:)? permission denied to set parameter "auto_explain\.log_level"/,
		"permission failure logged");

}    # end queries run as regress_user1

$node->safe_psql(
	"postgres", q{
REVOKE SET ON PARAMETER auto_explain.log_format FROM regress_user1;
DROP USER regress_user1;
});

# Test pg_get_loaded_modules() function.  This function is particularly
# useful for modules with no SQL presence, such as auto_explain.

my $res = $node->safe_psql(
	"postgres", q{
SELECT module_name,
       version = current_setting('server_version') as version_ok,
       regexp_replace(file_name, '\..*', '') as file_name_stripped
FROM pg_get_loaded_modules()
WHERE module_name = 'auto_explain';
});
like($res, qr/^auto_explain\|t\|auto_explain$/, "pg_get_loaded_modules() ok");

done_testing();
