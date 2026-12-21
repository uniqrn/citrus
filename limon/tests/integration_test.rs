use citrus_limon::{
    opentelemetry::proto::{
        collector::logs::v1::{ExportLogsServiceRequest, logs_service_client::LogsServiceClient},
        logs::v1::{LogRecord, ResourceLogs, ScopeLogs},
    },
    router,
};
use tonic::{codec::CompressionEncoding, transport::Server};
use tonic_srv::test_support::TestServer;

/// Needs a migrated PostgreSQL (schema + write_logs) configured through `SV__DB__*`.
/// Run with `cargo nextest run --run-ignored only`.
#[tokio::test]
#[ignore = "requires a migrated PostgreSQL database"]
async fn stores_exported_logs_in_postgres() {
    use citrus_limon::opentelemetry::proto::{
        common::v1::{AnyValue, InstrumentationScope, KeyValue, any_value::Value},
        resource::v1::Resource,
    };
    use serde_json::json;
    use std::time::{Duration, UNIX_EPOCH};

    let kv = |key: &str, value: &str| KeyValue {
        key: key.into(),
        value: Some(AnyValue {
            value: Some(Value::StringValue(value.into())),
        }),
        ..Default::default()
    };
    let service = format!("it-{}", std::process::id());
    let server = TestServer::start(router(Server::builder())).await.unwrap();
    let mut client = LogsServiceClient::new(server.channel());
    client
        .export(ExportLogsServiceRequest {
            resource_logs: vec![ResourceLogs {
                resource: Some(Resource {
                    attributes: vec![kv("service.name", &service), kv("host.name", "node-1")],
                    ..Default::default()
                }),
                scope_logs: vec![ScopeLogs {
                    scope: Some(InstrumentationScope {
                        name: "logger".into(),
                        version: "1.0".into(),
                        ..Default::default()
                    }),
                    log_records: vec![LogRecord {
                        time_unix_nano: 1_700_000_000_123_456_789,
                        severity_number: 9,
                        severity_text: "INFO".into(),
                        event_name: "page_view".into(),
                        body: Some(AnyValue {
                            value: Some(Value::StringValue("beacon".into())),
                        }),
                        trace_id: vec![1; 16],
                        span_id: vec![2; 8],
                        flags: 1,
                        attributes: vec![kv("url.path", "/")],
                        ..Default::default()
                    }],
                    ..Default::default()
                }],
                ..Default::default()
            }],
        })
        .await
        .unwrap();
    server.shutdown().await.unwrap();

    let db = pg_pool::pg::get().await.unwrap();
    let row = db
        .query_one(
            "select l.ts, l.severity_number, l.severity_text, l.event_name, l.body, l.trace_id,
                    l.span_id, l.trace_flags, l.attributes, l.scope_name, l.scope,
                    r.service_name, r.attributes
             from logs l join resources r on r.id = l.resource_id
             where l.service_name = $1",
            &[&service],
        )
        .await
        .unwrap();
    assert_eq!(
        row.get::<_, std::time::SystemTime>(0),
        UNIX_EPOCH + Duration::from_micros(1_700_000_000_123_456)
    );
    assert_eq!(row.get::<_, i16>(1), 9);
    assert_eq!(row.get::<_, Option<String>>(2).as_deref(), Some("INFO"));
    assert_eq!(
        row.get::<_, Option<String>>(3).as_deref(),
        Some("page_view")
    );
    assert_eq!(row.get::<_, String>(4), "beacon");
    assert_eq!(row.get::<_, Option<Vec<u8>>>(5), Some(vec![1; 16]));
    assert_eq!(row.get::<_, Option<Vec<u8>>>(6), Some(vec![2; 8]));
    assert_eq!(row.get::<_, Option<i16>>(7), Some(1));
    assert_eq!(
        row.get::<_, Option<serde_json::Value>>(8),
        Some(json!({"url.path": "/"}))
    );
    assert_eq!(row.get::<_, Option<String>>(9).as_deref(), Some("logger"));
    assert_eq!(
        row.get::<_, Option<serde_json::Value>>(10),
        Some(json!({"version": "1.0"}))
    );
    assert_eq!(
        row.get::<_, Option<String>>(11).as_deref(),
        Some(service.as_str())
    );
    assert_eq!(
        row.get::<_, serde_json::Value>(12),
        json!({"host.name": "node-1"})
    );
}

#[tokio::test]
async fn accepts_plain_and_gzip_exports_and_reports_rejections() {
    let server = TestServer::start(router(Server::builder())).await.unwrap();
    let client = LogsServiceClient::new(server.channel());

    for mut client in [
        client.clone(),
        client.send_compressed(CompressionEncoding::Gzip),
    ] {
        let response = client
            .export(ExportLogsServiceRequest::default())
            .await
            .unwrap();
        assert!(response.into_inner().partial_success.is_none());

        let response = client
            .export(ExportLogsServiceRequest {
                resource_logs: vec![ResourceLogs {
                    scope_logs: vec![ScopeLogs {
                        log_records: vec![
                            LogRecord::default(),
                            LogRecord {
                                time_unix_nano: 1,
                                ..Default::default()
                            },
                        ],
                        ..Default::default()
                    }],
                    ..Default::default()
                }],
            })
            .await
            .unwrap();
        let partial_success = response.into_inner().partial_success.unwrap();
        assert_eq!(partial_success.rejected_log_records, 2);
        assert!(!partial_success.error_message.is_empty());
    }

    server.shutdown().await.unwrap();
}
