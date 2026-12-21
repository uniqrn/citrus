CREATE TABLE "public"."export_config" (
    "id" boolean NOT NULL DEFAULT true CHECK (id),
    "enabled" boolean NOT NULL DEFAULT true,
    "destination" text CHECK (destination IS NULL OR btrim(destination) <> ''),
    "retention_interval" interval NOT NULL DEFAULT '7 days'::interval CHECK (retention_interval >= '00:00:00'::interval),
    "chunk_interval" interval NOT NULL DEFAULT '7 days'::interval CHECK (chunk_interval > '00:00:00'::interval),
    -- ~100MB of PostgreSQL heap per service_name chunk (~500B/row * 200,000 rows).
    "max_rows" integer NOT NULL DEFAULT 200000 CHECK (max_rows > 0),
    "compression" text NOT NULL DEFAULT 'zstd' CHECK (compression IN ('uncompressed', 'snappy', 'gzip', 'brotli', 'lz4', 'zstd')),
    PRIMARY KEY ("id")
);
