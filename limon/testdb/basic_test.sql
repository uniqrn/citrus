BEGIN;

-- Test-only shorthand for calling write_logs without scope arguments (rolled back on finish).
CREATE OR REPLACE FUNCTION write_logs(
	IN a_logs log_record[],
	IN a_service_name text DEFAULT NULL,
	IN a_resource jsonb DEFAULT NULL
)
	RETURNS bigint AS $$
	SELECT write_logs(a_logs, a_service_name, a_resource, NULL::text[], NULL::jsonb[], NULL::integer[]);
$$ LANGUAGE sql;

SELECT plan(29);

SELECT tables_are (
	'public',
	ARRAY[
	'export_config',
	'logs',
	'resources'
	]
);

-- single & multiple records
SELECT is(
	write_logs(array[row('2026-01-01 00:00:00.001+00', 9, 1, 'ev', 'INFO', '[INFO] test log', E'\\x96699b1bc2786ece36a965c7409d8d54', E'\\x659b2987fcb65b96', null)::log_record]),
	1::bigint,
	'1 record should be inserted & reported'
);

SELECT results_eq(
	$$ SELECT ts, severity_number, trace_flags, event_name, severity_text, body, trace_id, span_id, service_name, resource_id
	   FROM logs WHERE body = '[INFO] test log' $$,
	$$ VALUES ('2026-01-01 00:00:00.001+00'::timestamptz, 9::smallint, 1::smallint, 'ev'::text, 'INFO'::text, '[INFO] test log'::text,
	           E'\\x96699b1bc2786ece36a965c7409d8d54'::bytea, E'\\x659b2987fcb65b96'::bytea, null::text, null::bigint) $$,
	'record columns are stored as given'
);

SELECT is(
	write_logs(array[
		row('2026-01-01 00:01:00+00', 9, null, null, null, 'ordered 1', null, null, null)::log_record,
		row('2026-01-01 00:01:00+00', 9, null, null, null, 'ordered 2', null, null, null)::log_record
	]),
	2::bigint,
	'2 records should be inserted & reported'
);

SELECT ok(
	(SELECT array_agg(body ORDER BY id) = array['ordered 1', 'ordered 2'] FROM logs WHERE body LIKE 'ordered %'),
	'uuidv7 ids keep the batch order for identical timestamps'
);

-- optional columns and normalization
SELECT is(
	write_logs(array[row('2026-01-01 00:02:00+00', null, null, '', '', 'normalized', null, null, null)::log_record]),
	1::bigint,
	'optional fields default or normalize while body is required'
);

SELECT results_eq(
	$$ SELECT severity_number, event_name, severity_text, body FROM logs WHERE ts = '2026-01-01 00:02:00+00' $$,
	$$ VALUES (0::smallint, null::text, null::text, 'normalized'::text) $$,
	'null severity becomes 0 and empty optional texts become null'
);

SELECT throws_ok(
	$$ SELECT write_logs(array[row('2026-01-01 00:02:01+00', 9, null, 'page_view', null, null, null, null, null)::log_record]) $$,
	'23502', null,
	'null body is rejected by NOT NULL constraint'
);

SELECT throws_ok(
	$$ SELECT write_logs(array[row('2026-01-01 00:02:02+00', 9, null, 'page_view', null, '', null, null, null)::log_record]) $$,
	'23514', null,
	'empty body is rejected by CHECK constraint'
);

-- resources
SELECT is(
	write_logs(array[row('2026-01-01 00:03:00+00', 9, null, null, null, 'service only a', null, null, null)::log_record], 'web-beacon', null),
	1::bigint,
	'service name only'
);

SELECT is(
	write_logs(array[row('2026-01-01 00:03:01+00', 9, null, null, null, 'service only b', null, null, null)::log_record], null, '{"service.name": "web-beacon"}'),
	1::bigint,
	'service.name in resource json'
);

SELECT results_eq(
	$$ SELECT service_name, resource_id FROM logs WHERE body LIKE 'service only %' ORDER BY ts $$,
	$$ VALUES ('web-beacon'::text, null::bigint), ('web-beacon', null) $$,
	'service name is promoted and no resource row is needed'
);

SELECT is_empty(
	$$ SELECT 1 FROM resources $$,
	'resources stays empty without extra attributes'
);

SELECT is(
	write_logs(array[row('2026-01-01 10:30:00+00', 9, null, null, null, 'rich a', null, null, null)::log_record],
		'api', '{"host.name": "node-1", "k8s.pod.name": "api-1"}'),
	1::bigint,
	'resource with extra attributes'
);

SELECT results_eq(
	$$ SELECT r.service_name, r.attributes, r.max_ts, l.service_name
	   FROM logs l JOIN resources r ON l.resource_id = r.id WHERE l.body = 'rich a' $$,
	$$ VALUES ('api'::text, '{"host.name": "node-1", "k8s.pod.name": "api-1"}'::jsonb,
	           '2026-01-01 11:00:00+00'::timestamptz, 'api'::text) $$,
	'resource keeps service name and other attributes; max_ts is rounded up to the hour'
);

SELECT is(
	write_logs(array[row('2026-01-01 10:45:00+00', 9, null, null, null, 'rich b', null, null, null)::log_record],
		'api', '{"host.name": "node-1", "k8s.pod.name": "api-1"}'),
	1::bigint,
	'same resource again'
);

SELECT is(
	(SELECT count(*) FROM resources),
	1::bigint,
	'identical resources are deduplicated'
);

SELECT is(
	write_logs(array[row('2026-01-01 12:15:00+00', 9, null, null, null, 'rich c', null, null, null)::log_record],
		'api', '{"host.name": "node-1", "k8s.pod.name": "api-1"}'),
	1::bigint,
	'same resource later'
);

SELECT is(
	(SELECT max_ts FROM resources),
	'2026-01-01 13:00:00+00'::timestamptz,
	'max_ts advances with newer logs'
);

SELECT is(
	write_logs(array[row('2026-01-01 10:50:00+00', 9, null, null, null, 'rich d', null, null, null)::log_record],
		'api', '{"host.name": "node-1", "k8s.pod.name": "api-1"}'),
	1::bigint,
	'late log for the same resource'
);

SELECT is(
	(SELECT max_ts FROM resources),
	'2026-01-01 13:00:00+00'::timestamptz,
	'max_ts never moves backwards'
);

SELECT is(
	write_logs(array[row('2026-01-01 12:20:00+00', 9, null, null, null, 'other service', null, null, null)::log_record],
		'worker', '{"host.name": "node-1", "k8s.pod.name": "api-1"}'),
	1::bigint,
	'same attributes under another service'
);

SELECT is(
	(SELECT count(DISTINCT resource_id) FROM logs WHERE body IN ('rich a', 'other service')),
	2::bigint,
	'service name is part of the resource identity'
);

-- scopes
SELECT is(
	write_logs(
		ARRAY[
			ROW('2026-01-01 14:00:00+00', 9, null, null, null, 'scoped first', null, null, null)::log_record,
			ROW('2026-01-01 14:00:01+00', 9, null, null, null, 'scoped second', null, null, null)::log_record,
			ROW('2026-01-01 14:00:02+00', 9, null, null, null, 'unscoped', null, null, null)::log_record
		],
		'scope-test', null,
		ARRAY['first', 'second', null],
		ARRAY[null, '{"version": "1.0"}'::jsonb, null],
		ARRAY[1, 2, 3]
	),
	3::bigint,
	'one batch can contain records from multiple scopes'
);

SELECT results_eq(
	$$ SELECT body, scope_name, scope FROM logs WHERE service_name = 'scope-test' ORDER BY ts $$,
	$$ VALUES ('scoped first'::text, 'first'::text, null::jsonb),
	          ('scoped second', 'second', '{"version": "1.0"}'::jsonb),
	          ('unscoped', null, null) $$,
	'each log is stored with the right scope'
);

SELECT throws_ok(
	$$ SELECT write_logs(
		ARRAY[ROW('2026-01-01 15:00:00+00', 9, null, null, null, 'bad scope index', null, null, null)::log_record],
		null, null, ARRAY['first'], ARRAY[null::jsonb], ARRAY[2]) $$,
	'22023', 'Log record scope index is out of range',
	'out-of-range scope indices are rejected'
);

SELECT throws_ok(
	$$ SELECT write_logs(
		ARRAY[ROW('2026-01-01 15:00:00+00', 9, null, null, null, 'mismatch', null, null, null)::log_record],
		null, null, ARRAY['first'], ARRAY[null::jsonb], ARRAY[1, 1]) $$,
	'22023', 'Expected one scope index per log record',
	'mismatched scope arrays are rejected'
);

-- constraint violations roll the whole batch back
SELECT throws_ok(
	$$ SELECT write_logs(
		ARRAY[
			ROW('2026-01-01 16:00:00+00', 9, null, null, null, 'valid row', null, null, null)::log_record,
			ROW('2026-01-01 16:00:01+00', 9, null, null, null, 'bad trace id', E'\\x0102', null, null)::log_record
		],
		'rollback-test', '{"host.name": "rollback"}') $$,
	'23514', null,
	'a row that violates a constraint fails the batch'
);

SELECT is_empty(
	$$ SELECT 1 FROM logs WHERE service_name = 'rollback-test'
	   UNION ALL
	   SELECT 1 FROM resources WHERE service_name = 'rollback-test' $$,
	'a failed batch leaves neither the log row nor its resource'
);

SELECT * FROM finish();
ROLLBACK;
