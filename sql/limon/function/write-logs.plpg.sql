CREATE OR REPLACE FUNCTION write_logs(
  IN a_logs log_record[], a_service_name text, a_resource jsonb,
  a_scope_names text[], a_scopes jsonb[], a_scope_indices integer[]
)
  RETURNS bigint AS $$
DECLARE
  v_inserted bigint;
  v_service_name text := nullif(a_service_name, '');
  v_resource jsonb := a_resource;
  v_resource_id bigint := null;
  v_batch_max_ts timestamptz;
  v_rounded_max_ts timestamptz;
BEGIN
  if a_logs is null then
    raise exception 'Log record array must not be null' using errcode = '22004';
  end if;

  if not (
    (a_scope_names is null and a_scopes is null and a_scope_indices is null)
    or (
      a_scope_names is not null and a_scopes is not null and a_scope_indices is not null
      and cardinality(a_scope_names) = cardinality(a_scopes)
      and cardinality(a_scope_indices) = cardinality(a_logs)
      and coalesce(array_ndims(a_scope_names), 1) <= 1
      and coalesce(array_ndims(a_scopes), 1) <= 1
      and coalesce(array_ndims(a_scope_indices), 1) <= 1
    )
  ) then
    raise exception 'Expected one scope index per log record' using errcode = '22023';
  end if;

  if exists (
    select 1 from unnest(a_scope_indices) as s(scope_index)
    where s.scope_index is null or s.scope_index < 1 or s.scope_index > cardinality(a_scopes)
  ) then
    raise exception 'Log record scope index is out of range' using errcode = '22023';
  end if;

  if v_resource is not null then
    if jsonb_typeof(v_resource) <> 'object' then
      raise exception 'Resource attributes must be a JSON object' using errcode = '22023';
    end if;
    if v_service_name is null and jsonb_typeof(v_resource->'service.name') = 'string' then
      v_service_name := nullif(v_resource->>'service.name', '');
    end if;
    v_resource := v_resource - 'service.name';
    if v_resource = '{}'::jsonb then
      v_resource := null;
    end if;
  end if;

  if cardinality(a_logs) = 0 then
    return 0;
  end if;

  if v_resource is not null then
    select max(l.ts) into v_batch_max_ts from unnest(a_logs) as l;
    if v_batch_max_ts is not null then
      v_rounded_max_ts := date_trunc('hour', v_batch_max_ts, 'UTC') + interval '1 hour';
      v_resource_id := (
        'x' || encode(substr(sha256(convert_to(
          jsonb_build_array(v_service_name, v_resource)::text, 'UTF8')), 1, 8), 'hex')
      )::bit(64)::bigint;

      if not exists (
        select 1 from resources
        where id = v_resource_id and max_ts >= v_rounded_max_ts
      ) then
        insert into resources (id, max_ts, service_name, attributes)
          values (v_resource_id, v_rounded_max_ts, v_service_name, v_resource)
          on conflict (id) do update
            set max_ts = greatest(resources.max_ts, excluded.max_ts)
            where resources.max_ts < excluded.max_ts;
      end if;
    end if;
  end if;

  insert into logs (ts, resource_id, severity_number, trace_flags, service_name, scope_name,
                    event_name, severity_text, body, trace_id, span_id, attributes, scope)
    select l.ts, v_resource_id, coalesce(l.severity_number, 0), l.trace_flags, v_service_name,
      nullif(a_scope_names[array_lower(a_scope_names, 1) + (s.scope_index - 1)], ''),
      nullif(l.event_name, ''), nullif(l.severity_text, ''), l.body, l.trace_id, l.span_id,
      l.attributes, a_scopes[array_lower(a_scopes, 1) + (s.scope_index - 1)]
    from unnest(a_logs) with ordinality as l
    left join unnest(a_scope_indices) with ordinality as s(scope_index, ordinality)
      on s.ordinality = l.ordinality
    order by l.ordinality;

  get diagnostics v_inserted = row_count;
  return v_inserted;
END;
$$ LANGUAGE plpgsql;
