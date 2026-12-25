# citrus-limon

An OTLP gRPC log store that writes logs to PostgreSQL (`logs` / `resources`) and archives them as Hive-partitioned Parquet files via `pg_parquet`.

## Exporting to Parquet (`export_logs`)

Exporting log data and deleting the corresponding rows from PostgreSQL is driven by the `CALL export_logs()` SQL procedure, intended to be invoked periodically by an external scheduler such as a Kubernetes CronJob running `psql`.

### Prerequisites

- The `pg_parquet` extension must be enabled in the target database:
  ```sql
  CREATE EXTENSION IF NOT EXISTS pg_parquet;
  ```
- The executing role must have write permissions for the target destination:
  - Local filesystem path: superuser or `pg_write_server_files`
  - Object store URI (`s3://`, `gs://`, etc.): `parquet_object_store_write` along with the required `pg_parquet` profile/credentials

### Basic Usage

Run `CALL export_logs()` from a CronJob or script. Pass `-v ON_ERROR_STOP=1` so permission, path, or storage failures exit non-zero and surface immediately.

```bash
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -c "CALL export_logs();"
```

To cap the number of chunks processed in a single run, pass `a_max_chunks`:

```sql
CALL export_logs(a_max_chunks => 10);
```

#### How It Works

1. Acquires a session-level advisory lock (`pg_try_advisory_lock`) and exits cleanly if another export is already running.
2. Exports and deletes one chunk at a time (a single `service_name`, a single UTC year/month, at most `max_rows` rows) in a single atomic statement, committing after **each chunk**:
   - **Priority 1 (highest)**: If any `service_name` has `>= max_rows` rows in `logs`, immediately exports up to `max_rows` rows from its oldest UTC month even before `retention_interval` elapses, preventing spikes from permanently inflating reusable heap pages.
   - **Priority 2**: Groups rows into fixed UTC calendar buckets sized by `chunk_interval`—aligned to UTC `00:00` each day (clamped to midnight) for sub-day intervals, to UTC month start (clamped to month end) for day-or-longer intervals, or to full UTC months for month/year intervals. A bucket is exported (capped by `max_rows`) only after its end boundary has aged past `retention_interval`, preventing frequent CronJobs from drifting or emitting tiny per-run files while keeping PostgreSQL retention within `retention_interval + chunk_interval`.
3. After the chunk loop finishes, deletes expired unreferenced rows from `resources` (`prune_resources`), writes execution status to `{destination}/_process/pg.parquet`, and commits.
   - `_process/pg.parquet` is written even when 0 chunks are exported (e.g., during initial operation before `retention_interval` elapses), ensuring misconfigured paths, permissions, or credentials fail on the very first scheduled run.

### Kubernetes CronJob Sample

A **sample** manifest is bundled at [`cronjob/yaml/export-cronjob.yaml`](cronjob/yaml/export-cronjob.yaml). It is a starting point to adapt to your environment (namespace, schedule, Secret, image, resources, etc.), not something to apply as-is. It is rendered from the reusable CUE definition `#ExportLogsCronJob` in [`cronjob/export_cronjob.cue`](cronjob/export_cronjob.cue) (module `unicorn.limited/citrus/limon/cronjob`, package `limon`). The default command is:

```bash
psql -X -w -v ON_ERROR_STOP=1 -c "CALL public.export_logs(a_max_chunks => 10);"
```

Connection settings are taken from libpq environment variables in the Secret referenced by `#secret_name` (default `limon-db`): `PGHOST`, `PGPORT`, `PGDATABASE`, `PGUSER`, `PGPASSWORD`, and optionally `PGSSLMODE`. Because `-w` disables password prompts, the job fails fast if credentials are missing.

Re-render the sample:

```bash
cd cronjob && cue export -e '#ExportLogsCronJob' --out yaml > yaml/export-cronjob.yaml
```

Reuse from another CUE module by overriding the `#`-parameters; extra Kubernetes fields can be unified directly:

```cue
import limon "unicorn.limited/citrus/limon/cronjob:limon"

export_logs: limon.#ExportLogsCronJob & {
	#namespace:   "logging"
	#schedule:    "15 * * * *"
	#max_chunks:  25
	#secret_name: "my-db"
	spec: jobTemplate: spec: template: spec: serviceAccountName: "limon-export"
}
```

Other parameters include `#time_zone`, `#image`, `#sql`, `#command` / `#args`, `#env`, `#env_from`, `#resources`, and `#active_deadline_seconds`.

### Output Layout

```text
{destination}/
├── _process/
│   └── pg.parquet
└── service={service}/
    └── month=YYYY-MM/
        └── part-{YYYYMMDDTHHMMSSZ}-{uuidv7}.parquet
```

- **Data files**: Contains all `logs` columns except `id` and `resource_id`, with `resources.attributes` joined as `resource_attributes` (rows are ordered by `(ts, id)` within each file). The Hive partition key is named `service` (rather than `service_name`) to avoid colliding with the raw `service_name` column inside Parquet files when values are `NULL` (mapped to `__HIVE_DEFAULT_PARTITION__`) or sanitized for path safety. `{YYYYMMDDTHHMMSSZ}` is the chunk's UTC start timestamp (`range_start`).
- **`_process/pg.parquet`**: A single overwritten status file recording `executed_at`, `database_name`, `exported_chunks`, `exported_rows`, and `pruned_resources`. Its leading underscore keeps it out of Hive partition scans (`service=*/month=*/*.parquet`).

### Configuration (`export_config`)

`export_config` is a per-database singleton table (use separate databases when different retention policies are needed). If no row is inserted, the defaults below apply automatically.

| Column | Default | Description |
|---|---|---|
| `enabled` | `true` | Set to `false` to pause `export_logs()` |
| `destination` | `NULL` | Root output path or URI (`s3://...`, etc.). When `NULL`, resolves to `$PGDATA/parquet/{current_database()}` |
| `retention_interval` | `7 days` | How long logs are retained in PostgreSQL |
| `chunk_interval` | `7 days` | Fixed UTC bucket size for Priority 2 (`< 1 day`: aligned to UTC `00:00` daily; `>= 1 day`: aligned to UTC month start; month/year intervals: full UTC month). Max PG retention is `retention_interval + chunk_interval` |
| `max_rows` | `200000` | Per-`service_name` spillover threshold and chunk cap (~100 MB of PostgreSQL heap) |
| `compression` | `'zstd'` | Parquet compression codec (`uncompressed`, `snappy`, `gzip`, `brotli`, `lz4`, `zstd`) |

Examples for updating settings or pausing exports:

```sql
INSERT INTO export_config (destination, retention_interval, chunk_interval, max_rows)
VALUES ('s3://my-bucket/limon', interval '7 days', interval '1 day', 200000)
ON CONFLICT (id) DO UPDATE
SET destination = excluded.destination,
    retention_interval = excluded.retention_interval,
    chunk_interval = excluded.chunk_interval,
    max_rows = excluded.max_rows;

-- Pause exports
INSERT INTO export_config (enabled) VALUES (false)
ON CONFLICT (id) DO UPDATE SET enabled = false;
```

### Optional Maintenance (`VACUUM` / `REINDEX`)

PostgreSQL does not allow `VACUUM` or `REINDEX CONCURRENTLY` to run inside a procedure. Relying on `autovacuum` is usually sufficient, but you can optionally run `VACUUM` from the CronJob after `CALL export_logs()` to reclaim dead tuples immediately:

```bash
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 <<'SQL'
CALL export_logs();
-- Optional: reclaim dead tuples immediately instead of waiting for autovacuum
VACUUM (ANALYZE) public.logs;
VACUUM (ANALYZE) public.resources;
SQL
```

Optionally, rebuild the BRIN index periodically (e.g. monthly) to restore physical ordering correlation after heavy deletes:

```sql
REINDEX INDEX CONCURRENTLY public.index_logs_on_ts;
```
