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

SELECT plan(32);

-- 1. Singleton constraint and defaults on export_config
INSERT INTO export_config DEFAULT VALUES;

SELECT results_eq(
	$$ SELECT id, enabled, destination, retention_interval, chunk_interval, max_rows, compression
	   FROM export_config $$,
	$$ VALUES (true, true, null::text, interval '7 days', interval '7 days', 200000, 'zstd'::text) $$,
	'export_config defaults match retention/chunk 7 days, max_rows 200000, zstd'
);

SELECT throws_ok(
	$$ INSERT INTO export_config (id) VALUES (false) $$,
	'23514', null,
	'export_config enforces singleton row via CHECK (id)'
);

-- Configure deterministic test output path and small thresholds
UPDATE export_config
SET destination = '/tmp/citrus_limon_pgtap_export',
    retention_interval = interval '7 days',
    chunk_interval = interval '7 days',
    max_rows = 3,
    compression = 'zstd';

-- 2. Nothing to export when logs is empty
SELECT is_empty(
	$$ SELECT * FROM export_logs_chunk('2026-12-21 00:00:00+00') $$,
	'export_logs_chunk returns empty when no logs exist'
);

-- 3. Priority 1: max_rows spike preempts retention_interval
-- Insert 4 recent rows for 'spike-svc' (all within retention window!) and 1 old row for 'old-svc'
SELECT is(
	write_logs(
		ARRAY[
			ROW('2026-12-20 10:00:00+00', 9, 1, 'ev', 'INFO', 'spike 1', E'\\x0102030405060708090a0b0c0d0e0f10', E'\\x0102030405060708', '{"seq": 1}'::jsonb)::log_record,
			ROW('2026-12-20 10:00:00+00', 9, 1, 'ev', 'INFO', 'spike 2', null, null, '{"seq": 2}'::jsonb)::log_record,
			ROW('2026-12-20 10:00:01+00', 9, null, null, null, 'spike 3', null, null, '{"seq": 3}'::jsonb)::log_record,
			ROW('2026-12-20 10:00:02+00', 9, null, null, null, 'spike 4', null, null, '{"seq": 4}'::jsonb)::log_record
		],
		'spike-svc', '{"host.name": "node-1"}'
	),
	4::bigint,
	'inserted 4 recent rows for spike-svc'
);

SELECT is(
	write_logs(
		ARRAY[
			ROW('2026-11-28 00:00:00+00', 9, null, null, null, 'nov old', null, null, null)::log_record,
			ROW('2026-12-02 00:00:00+00', 9, null, null, null, 'dec old', null, null, null)::log_record
		],
		'old-svc', '{"host.name": "node-old"}'
	),
	2::bigint,
	'inserted 2 old rows across month boundary for old-svc'
);

CREATE TEMP TABLE test_chunk_1 AS
SELECT * FROM export_logs_chunk('2026-12-21 00:00:00+00');

SELECT results_eq(
	$$ SELECT service_name, exported_rows FROM test_chunk_1 $$,
	$$ VALUES ('spike-svc'::text, 3::bigint) $$,
	'Priority 1 exports max_rows (3) of spike-svc before retention-expired logs'
);

SELECT ok(
	(SELECT file_uri ~ '^/tmp/citrus_limon_pgtap_export/service=spike-svc/month=2026-12/part-20261220T100000Z-[0-9a-f-]+\.parquet$'
	 FROM test_chunk_1),
	'Parquet URI follows Hive service/month layout with UTC start timestamp and unique uuidv7 filename'
);

-- Verify Parquet schema drops id and resource_id, includes resource_attributes
SELECT bag_eq(
	$$ SELECT name FROM parquet.schema((SELECT file_uri FROM test_chunk_1)) WHERE name <> 'arrow_schema' $$,
	$$ VALUES
		('ts'::text),
		('severity_number'),
		('trace_flags'),
		('service_name'),
		('scope_name'),
		('event_name'),
		('severity_text'),
		('body'),
		('trace_id'),
		('span_id'),
		('attributes'),
		('scope'),
		('resource_attributes')
	$$,
	'Parquet schema omits id/resource_id and includes joined resource_attributes'
);

-- Verify exported Parquet contents preserve order and resource attributes
CREATE TEMP TABLE parquet_readback (
	ts timestamptz,
	severity_number smallint,
	trace_flags smallint,
	service_name text,
	scope_name text,
	event_name text,
	severity_text text,
	body text,
	trace_id bytea,
	span_id bytea,
	attributes jsonb,
	scope jsonb,
	resource_attributes jsonb
);

DO $$
DECLARE
	v_uri text;
BEGIN
	SELECT file_uri INTO v_uri FROM test_chunk_1;
	EXECUTE format('COPY parquet_readback FROM %L WITH (format ''parquet'')', v_uri);
END $$;

SELECT results_eq(
	$$ SELECT body, resource_attributes FROM parquet_readback $$,
	$$ VALUES
		('spike 1'::text, '{"host.name": "node-1"}'::jsonb),
		('spike 2', '{"host.name": "node-1"}'::jsonb),
		('spike 3', '{"host.name": "node-1"}'::jsonb)
	$$,
	'Parquet file preserves batch order (ts, id) and joined resource attributes'
);

SELECT results_eq(
	$$ SELECT body FROM logs WHERE service_name = 'spike-svc' $$,
	$$ VALUES ('spike 4'::text) $$,
	'only the remaining 1 row stays in PG for spike-svc'
);

-- 4. Priority 2: retention_interval + UTC month boundary clamping
CREATE TEMP TABLE test_chunk_2 AS
SELECT * FROM export_logs_chunk('2026-12-21 00:00:00+00');

SELECT results_eq(
	$$ SELECT service_name, exported_rows FROM test_chunk_2 $$,
	$$ VALUES ('old-svc'::text, 1::bigint) $$,
	'Priority 2 clamps chunk to UTC month boundary (Nov row only)'
);

SELECT ok(
	(SELECT file_uri ~ '^/tmp/citrus_limon_pgtap_export/service=old-svc/month=2026-11/part-20261128T000000Z-[0-9a-f-]+\.parquet$'
	 FROM test_chunk_2),
	'November log lands in service=old-svc/month=2026-11'
);

CREATE TEMP TABLE test_chunk_3 AS
SELECT * FROM export_logs_chunk('2026-12-21 00:00:00+00');

SELECT results_eq(
	$$ SELECT service_name, exported_rows FROM test_chunk_3 $$,
	$$ VALUES ('old-svc'::text, 1::bigint) $$,
	'Next chunk exports the December old-svc row separately'
);

SELECT ok(
	(SELECT file_uri ~ '^/tmp/citrus_limon_pgtap_export/service=old-svc/month=2026-12/part-20261202T000000Z-[0-9a-f-]+\.parquet$'
	 FROM test_chunk_3),
	'December log lands in service=old-svc/month=2026-12'
);

-- 5. NULL and unsafe service_name sanitization
SELECT is(
	write_logs(
		ARRAY[ROW('2026-10-01 00:00:00+00', 9, null, null, null, 'null svc', null, null, null)::log_record],
		null, null
	),
	1::bigint,
	'inserted old row with NULL service_name'
);

SELECT is(
	write_logs(
		ARRAY[ROW('2026-10-02 00:00:00+00', 9, null, null, null, 'unsafe svc', null, null, null)::log_record],
		'../evil/svc name', null
	),
	1::bigint,
	'inserted old row with unsafe service_name'
);

SELECT ok(
	(SELECT file_uri ~ '^/tmp/citrus_limon_pgtap_export/service=__HIVE_DEFAULT_PARTITION__/month=2026-10/part-20261001T000000Z-[0-9a-f-]+\.parquet$'
	 FROM export_logs_chunk('2026-12-21 00:00:00+00')),
	'NULL service_name maps to __HIVE_DEFAULT_PARTITION__'
);

SELECT ok(
	(SELECT file_uri ~ '^/tmp/citrus_limon_pgtap_export/service=\.\._evil_svc_name-[0-9a-f]{8}/month=2026-10/part-20261002T000000Z-[0-9a-f-]+\.parquet$'
	 FROM export_logs_chunk('2026-12-21 00:00:00+00')),
	'unsafe service_name is sanitized without path traversal'
);

-- 6. prune_resources removes unreferenced expired resources but keeps active ones
SELECT is(
	prune_resources('2026-12-21 00:00:00+00'),
	1::bigint,
	'prune_resources deletes expired unreferenced old-svc resource'
);

SELECT results_eq(
	$$ SELECT service_name FROM resources $$,
	$$ VALUES ('spike-svc'::text) $$,
	'active spike-svc resource is preserved'
);

-- 7. Priority 2 waits for full chunk_interval (or UTC month end) and coalesces within a month
DELETE FROM logs WHERE service_name = 'spike-svc';

UPDATE export_config
SET retention_interval = interval '2 days',
    chunk_interval = interval '5 hours',
    max_rows = 10;

SELECT is(
	write_logs(
		ARRAY[
			ROW('2026-12-22 16:00:00+00', 9, null, null, null, 'batch 1', null, null, null)::log_record,
			ROW('2026-12-22 19:00:00+00', 9, null, null, null, 'batch 2', null, null, null)::log_record
		],
		'batch-svc', null
	),
	2::bigint,
	'inserted 2 rows spanning 3 hours for batch-svc'
);

-- 1 hour past retention_interval (cutoff = 2026-12-22 17:00): still within 5-hour chunk_interval
SELECT is_empty(
	$$ SELECT * FROM export_logs_chunk('2026-12-24 17:00:00+00') $$,
	'Priority 2 waits until a full chunk_interval has elapsed past retention_interval'
);

-- 5 hours past retention_interval (cutoff = 2026-12-22 21:00): exports both rows together
SELECT results_eq(
	$$ SELECT service_name, exported_rows FROM export_logs_chunk('2026-12-24 21:00:00+00') $$,
	$$ VALUES ('batch-svc'::text, 2::bigint) $$,
	'Priority 2 exports accumulated rows once chunk_interval has elapsed past retention_interval'
);

-- Multiple chunk_intervals within the same UTC month coalesce into a single chunk when under max_rows
SELECT is(
	write_logs(
		ARRAY[
			ROW('2026-12-01 00:00:00+00', 9, null, null, null, 'coalesce 1', null, null, null)::log_record,
			ROW('2026-12-01 12:00:00+00', 9, null, null, null, 'coalesce 2', null, null, null)::log_record
		],
		'coalesce-svc', null
	),
	2::bigint,
	'inserted 2 old rows 12 hours apart (> 5h chunk_interval) in the same month'
);

SELECT results_eq(
	$$ SELECT service_name, exported_rows FROM export_logs_chunk('2026-12-24 21:00:00+00') $$,
	$$ VALUES ('coalesce-svc'::text, 2::bigint) $$,
	'Priority 2 coalesces eligible rows in the same UTC month instead of splitting by chunk_interval'
);

-- Partial window at UTC month end flushes once the month boundary ages past retention_interval
SELECT is(
	write_logs(
		ARRAY[ROW('2026-12-31 22:00:00+00', 9, null, null, null, 'month end', null, null, null)::log_record],
		'monthend-svc', null
	),
	1::bigint,
	'inserted row 2 hours before UTC month end'
);

SELECT results_eq(
	$$ SELECT service_name, exported_rows FROM export_logs_chunk('2027-01-03 00:00:00+00') $$,
	$$ VALUES ('monthend-svc'::text, 1::bigint) $$,
	'Priority 2 flushes partial window once UTC month end ages past retention_interval'
);

-- 8. enabled = false pauses export
SELECT is(
	write_logs(
		ARRAY[ROW('2026-09-01 00:00:00+00', 9, null, null, null, 'paused', null, null, null)::log_record],
		'paused-svc', null
	),
	1::bigint,
	'inserted old row while testing enabled flag'
);

UPDATE export_config SET enabled = false;

SELECT is_empty(
	$$ SELECT * FROM export_logs_chunk('2026-12-21 00:00:00+00') $$,
	'export_logs_chunk does nothing when enabled = false'
);

-- 9. write_export_status writes /_process/pg.parquet and surfaces unwritable paths
UPDATE export_config SET enabled = true;

SELECT is(
	write_export_status('2026-12-21 00:00:00+00', 3, 5, 1),
	'/tmp/citrus_limon_pgtap_export/_process/pg.parquet',
	'write_export_status writes /_process/pg.parquet under configured destination'
);

CREATE TEMP TABLE status_readback (
	executed_at timestamptz,
	database_name text,
	exported_chunks integer,
	exported_rows bigint,
	pruned_resources bigint
);

COPY status_readback FROM '/tmp/citrus_limon_pgtap_export/_process/pg.parquet' WITH (format 'parquet');

SELECT results_eq(
	$$ SELECT executed_at, exported_chunks, exported_rows, pruned_resources FROM status_readback $$,
	$$ VALUES ('2026-12-21 00:00:00+00'::timestamptz, 3, 5::bigint, 1::bigint) $$,
	'_process/pg.parquet records execution timestamp and export stats'
);

UPDATE export_config SET destination = '/proc/citrus_limon_unwritable';

SELECT throws_ok(
	$$ SELECT write_export_status('2026-12-21 00:00:00+00') $$,
	null, null,
	'unwritable destination fails immediately in write_export_status'
);

SELECT * FROM finish();
ROLLBACK;
