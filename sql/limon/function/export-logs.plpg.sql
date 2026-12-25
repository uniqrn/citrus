CREATE OR REPLACE FUNCTION export_logs_chunk(IN a_now timestamptz DEFAULT now())
  RETURNS TABLE (
    service_name text,
    exported_rows bigint,
    file_uri text,
    range_start timestamptz,
    range_end timestamptz
  ) AS $$
DECLARE
  v_lock_key constant integer := hashtext('citrus_limon_export_logs');
  v_enabled boolean;
  v_destination text;
  v_retention interval;
  v_chunk_interval interval;
  v_max_rows integer;
  v_compression text;
  v_cutoff timestamptz;
  v_service_name text;
  v_oldest_ts timestamptz;
  v_month_start timestamptz;
  v_month_end timestamptz;
  v_range_start timestamptz;
  v_range_end timestamptz;
  v_base_uri text;
  v_service_part text;
  v_file_uri text;
  v_sql text;
  v_exported bigint;
BEGIN
  if a_now is null then
    raise exception 'Timestamp must not be null' using errcode = '22004';
  end if;

  if not pg_try_advisory_xact_lock(v_lock_key) then
    return;
  end if;

  select
    coalesce(c.enabled, true),
    c.destination,
    coalesce(c.retention_interval, interval '7 days'),
    coalesce(c.chunk_interval, interval '7 days'),
    coalesce(c.max_rows, 200000),
    coalesce(c.compression, 'zstd')
  into
    v_enabled, v_destination, v_retention, v_chunk_interval, v_max_rows, v_compression
  from (select true as id) s
  left join public.export_config c on c.id = s.id;

  if not v_enabled then
    return;
  end if;

  v_cutoff := a_now - v_retention;

  -- Priority 1: enforce max_rows per service_name even before retention_interval expires,
  -- so log spikes do not permanently inflate reusable heap pages.
  select l.service_name, min(l.ts)
  into v_service_name, v_oldest_ts
  from public.logs l
  group by l.service_name
  having count(*) >= v_max_rows
  order by count(*) desc, min(l.ts) asc, l.service_name asc nulls last
  limit 1;

  if found then
    v_month_start := date_trunc('month', v_oldest_ts, 'UTC');
    v_month_end := ((v_month_start AT TIME ZONE 'UTC') + interval '1 month') AT TIME ZONE 'UTC';
    v_range_start := v_oldest_ts;
    v_range_end := v_month_end;
  else
    -- Priority 2: align chunks to fixed UTC calendar buckets so exports do not drift with
    -- scheduler jitter. Sub-day chunk_interval values align to UTC 00:00 each day (never
    -- crossing midnight); day-or-longer intervals align to UTC month start (never crossing
    -- month end); intervals with month/year components align to UTC month boundaries.
    -- Each chunk exports one completed bucket (bucket_end <= v_cutoff).
    with per_service as (
      select
        l.service_name,
        min(l.ts) as oldest_ts,
        date_trunc('day', min(l.ts), 'UTC') as day_start,
        date_trunc('month', min(l.ts), 'UTC') as month_start
      from public.logs l
      where l.ts < v_cutoff
      group by l.service_name
    ),
    windowed as (
      select
        s.service_name,
        s.oldest_ts,
        s.month_start,
        case
          when extract(year from v_chunk_interval) <> 0
            or extract(month from v_chunk_interval) <> 0
            then ((s.month_start AT TIME ZONE 'UTC') + interval '1 month') AT TIME ZONE 'UTC'
          when v_chunk_interval < interval '1 day'
            then least(
              ((date_bin(v_chunk_interval, s.oldest_ts, s.day_start) AT TIME ZONE 'UTC') + v_chunk_interval) AT TIME ZONE 'UTC',
              ((s.day_start AT TIME ZONE 'UTC') + interval '1 day') AT TIME ZONE 'UTC'
            )
          else
            least(
              ((date_bin(v_chunk_interval, s.oldest_ts, s.month_start) AT TIME ZONE 'UTC') + v_chunk_interval) AT TIME ZONE 'UTC',
              ((s.month_start AT TIME ZONE 'UTC') + interval '1 month') AT TIME ZONE 'UTC'
            )
        end as bucket_end
      from per_service s
    )
    select w.service_name, w.oldest_ts, w.month_start, w.bucket_end
    into v_service_name, v_oldest_ts, v_month_start, v_range_end
    from windowed w
    where w.bucket_end <= v_cutoff
    order by w.oldest_ts asc, w.service_name asc nulls last
    limit 1;

    if not found then
      return;
    end if;

    v_range_start := v_oldest_ts;
  end if;

  if v_destination is null then
    v_base_uri := rtrim(current_setting('data_directory'), '/') || '/parquet/' || current_database();
  else
    v_base_uri := rtrim(btrim(v_destination), '/');
  end if;

  if v_service_name is null then
    v_service_part := '__HIVE_DEFAULT_PARTITION__';
  elsif v_service_name ~ '^[A-Za-z0-9._-]+$'
    and v_service_name not in ('.', '..')
    and length(v_service_name) <= 128 then
    v_service_part := v_service_name;
  else
    v_service_part := left(
      regexp_replace(v_service_name, '[^A-Za-z0-9._-]+', '_', 'g'),
      64
    ) || '-' || substr(md5(v_service_name), 1, 8);
  end if;

  v_file_uri := format(
    '%s/service=%s/month=%s/part-%s-%s.parquet',
    v_base_uri,
    v_service_part,
    to_char(v_month_start AT TIME ZONE 'UTC', 'YYYY-MM'),
    to_char(v_range_start AT TIME ZONE 'UTC', 'YYYYMMDD"T"HH24MISS"Z"'),
    uuidv7()
  );

  -- Delete and export the exact same rows atomically in a single statement.
  -- `id` is used only for deterministic ordering and omitted from Parquet output.
  v_sql := format(
    $copy$
      COPY (
        WITH target AS (
          SELECT ctid
          FROM public.logs
          WHERE service_name IS NOT DISTINCT FROM %L
            AND ts >= %L::timestamptz
            AND ts < %L::timestamptz
          ORDER BY ts, id
          LIMIT %s
          FOR UPDATE SKIP LOCKED
        ),
        deleted AS (
          DELETE FROM public.logs l
          USING target t
          WHERE l.ctid = t.ctid
          RETURNING l.*
        )
        SELECT
          d.ts,
          d.severity_number,
          d.trace_flags,
          d.service_name,
          d.scope_name,
          d.event_name,
          d.severity_text,
          d.body,
          d.trace_id,
          d.span_id,
          d.attributes,
          d.scope,
          r.attributes AS resource_attributes
        FROM deleted d
        LEFT JOIN public.resources r ON r.id = d.resource_id
        ORDER BY d.ts, d.id
      ) TO %L WITH (format 'parquet', compression %L)
    $copy$,
    v_service_name,
    v_range_start,
    v_range_end,
    v_max_rows,
    v_file_uri,
    v_compression
  );

  execute v_sql;
  get diagnostics v_exported = row_count;

  return query
    select v_service_name, v_exported, v_file_uri, v_range_start, v_range_end;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION prune_resources(IN a_now timestamptz DEFAULT now())
  RETURNS bigint AS $$
DECLARE
  v_retention interval;
  v_deleted bigint;
BEGIN
  if a_now is null then
    raise exception 'Timestamp must not be null' using errcode = '22004';
  end if;

  select coalesce(c.retention_interval, interval '7 days')
  into v_retention
  from (select true as id) s
  left join public.export_config c on c.id = s.id;

  delete from public.resources r
  where r.max_ts < (a_now - v_retention)
    and not exists (
      select 1 from public.logs l where l.resource_id = r.id
    );

  get diagnostics v_deleted = row_count;
  return v_deleted;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION write_export_status(
  IN a_now timestamptz DEFAULT now(),
  IN a_exported_chunks integer DEFAULT 0,
  IN a_exported_rows bigint DEFAULT 0,
  IN a_pruned_resources bigint DEFAULT 0
)
  RETURNS text AS $$
DECLARE
  v_destination text;
  v_compression text;
  v_base_uri text;
  v_status_uri text;
BEGIN
  if a_now is null then
    raise exception 'Timestamp must not be null' using errcode = '22004';
  end if;

  select
    c.destination,
    coalesce(c.compression, 'zstd')
  into
    v_destination, v_compression
  from (select true as id) s
  left join public.export_config c on c.id = s.id;

  if v_destination is null then
    v_base_uri := rtrim(current_setting('data_directory'), '/') || '/parquet/' || current_database();
  else
    v_base_uri := rtrim(btrim(v_destination), '/');
  end if;

  -- Underscore-prefixed path is ignored by Hive partition scans (service=*/month=*)
  -- and verifies destination writeability even when 0 chunks were exported.
  v_status_uri := format('%s/_process/pg.parquet', v_base_uri);

  execute format(
    $copy$
      COPY (
        SELECT
          %L::timestamptz AS executed_at,
          current_database() AS database_name,
          %s::integer AS exported_chunks,
          %s::bigint AS exported_rows,
          %s::bigint AS pruned_resources
      ) TO %L WITH (format 'parquet', compression %L)
    $copy$,
    a_now,
    coalesce(a_exported_chunks, 0),
    coalesce(a_exported_rows, 0),
    coalesce(a_pruned_resources, 0),
    v_status_uri,
    v_compression
  );

  return v_status_uri;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE PROCEDURE export_logs(
  IN a_now timestamptz DEFAULT now(),
  IN a_max_chunks integer DEFAULT NULL
)
  LANGUAGE plpgsql AS $$
DECLARE
  v_lock_key constant integer := hashtext('citrus_limon_export_logs');
  v_enabled boolean;
  v_chunks integer := 0;
  v_total_rows bigint := 0;
  v_pruned bigint := 0;
  v_chunk record;
BEGIN
  if a_now is null then
    raise exception 'Timestamp must not be null' using errcode = '22004';
  end if;
  if a_max_chunks is not null and a_max_chunks <= 0 then
    raise exception 'max_chunks must be positive' using errcode = '22023';
  end if;

  if not pg_try_advisory_lock(v_lock_key) then
    return;
  end if;

  select coalesce(c.enabled, true)
  into v_enabled
  from (select true as id) s
  left join public.export_config c on c.id = s.id;

  if not v_enabled then
    perform pg_advisory_unlock(v_lock_key);
    return;
  end if;

  loop
    begin
      select * into v_chunk from public.export_logs_chunk(a_now);
    exception when others then
      perform pg_advisory_unlock(v_lock_key);
      raise;
    end;
    exit when not found or v_chunk.exported_rows = 0;

    commit;

    v_chunks := v_chunks + 1;
    v_total_rows := v_total_rows + v_chunk.exported_rows;
    exit when a_max_chunks is not null and v_chunks >= a_max_chunks;
  end loop;

  begin
    v_pruned := public.prune_resources(a_now);
    perform public.write_export_status(a_now, v_chunks, v_total_rows, v_pruned);
  exception when others then
    perform pg_advisory_unlock(v_lock_key);
    raise;
  end;
  commit;

  perform pg_advisory_unlock(v_lock_key);
END;
$$;
