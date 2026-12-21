CREATE TYPE "public"."log_record" AS (
    "ts" timestamptz,
    "severity_number" smallint,
    "trace_flags" smallint,
    "event_name" text,
    "severity_text" text,
    "body" text,
    "trace_id" bytea,
    "span_id" bytea,
    "attributes" jsonb
);

CREATE TABLE "public"."logs" (
    "ts" timestamptz NOT NULL,
    "resource_id" bigint,
    "id" uuid NOT NULL DEFAULT uuidv7(),
    "severity_number" smallint NOT NULL DEFAULT 0 CHECK (severity_number BETWEEN 0 AND 24),
    "trace_flags" smallint CHECK (trace_flags BETWEEN 0 AND 255),
    "service_name" text,
    "scope_name" text,
    "event_name" text,
    "severity_text" text,
    -- Intentional limon invariant (stricter than OTLP): reject empty/body-less junk records.
    -- Structured/beacon events use a short marker string (e.g. 'beacon'), which compresses to ~0 in Parquet.
    "body" text NOT NULL CHECK (body <> ''),
    "trace_id" bytea CHECK (octet_length(trace_id) = 16),
    "span_id" bytea CHECK (octet_length(span_id) = 8),
    "attributes" jsonb,
    "scope" jsonb
);

CREATE INDEX index_logs_on_ts ON public.logs USING brin (ts);

CREATE INDEX index_logs_on_service_name ON public.logs USING brin (service_name text_bloom_ops);

CREATE INDEX index_logs_on_trace_id ON public.logs USING brin (trace_id bytea_bloom_ops);

CREATE TABLE "public"."resources" (
    "id" bigint NOT NULL,
    "max_ts" timestamptz NOT NULL,
    "service_name" text,
    "attributes" jsonb NOT NULL,
    PRIMARY KEY ("id")
);

CREATE INDEX index_resources_on_attributes ON public.resources USING gin (attributes jsonb_path_ops);

CREATE INDEX index_resources_on_max_ts ON public.resources USING btree (max_ts);
