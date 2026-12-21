use std::{error::Error as _, io};

use pg_pool::{Error as PgError, PoolError, pg};
use serde_json::{Value, json};
use tonic::{Request, Response, Status};

use crate::opentelemetry::proto::{
    collector::logs::v1::{
        ExportLogsPartialSuccess, ExportLogsServiceRequest, ExportLogsServiceResponse,
        logs_service_server::LogsService,
    },
    common::v1::any_value,
    logs::v1::{ResourceLogs, ScopeLogs},
};
use crate::pg_log_record::{PgLogRecord, convert_keyvalues_map, non_empty_text, sanitize_pg_text};

const SERVICE_NAME_KEY: &str = "service.name";

pub struct LogsServiceService {}

#[tonic::async_trait]
impl LogsService for LogsServiceService {
    async fn export(
        &self,
        request: Request<ExportLogsServiceRequest>,
    ) -> Result<Response<ExportLogsServiceResponse>, Status> {
        let message = request.into_inner();
        let mut rejected_log_records = 0;
        let batches: Vec<_> = message
            .resource_logs
            .iter()
            .filter_map(|resource| resource_batch(resource, &mut rejected_log_records))
            .collect();

        if !batches.is_empty() {
            let mut client = pg::get().await.map_err(pool_error_status)?;
            let transaction = client.transaction().await.map_err(pg_error_status)?;
            for batch in &batches {
                transaction
                    .query_one(
                        "select write_logs($1, $2, $3, $4, $5, $6)",
                        &[
                            &batch.logs,
                            &batch.service_name,
                            &batch.resource,
                            &batch.scope_names,
                            &batch.scopes,
                            &batch.scope_indices,
                        ],
                    )
                    .await
                    .map_err(pg_error_status)?;
            }
            transaction.commit().await.map_err(pg_error_status)?;
        }

        Ok(Response::new(ExportLogsServiceResponse {
            partial_success: (rejected_log_records > 0).then(|| ExportLogsPartialSuccess {
                rejected_log_records,
                error_message: "Log records are missing a timestamp or body".into(),
            }),
        }))
    }
}

fn pool_error_status(error: PoolError) -> Status {
    if let PoolError::Backend(error) = error {
        return pg_error_status(error);
    }

    log::error!("Failed to acquire PostgreSQL connection for OTLP logs: {error}");
    match error {
        PoolError::Timeout(_) | PoolError::Closed => Status::unavailable("DB unavailable"),
        _ => Status::internal("DB error"),
    }
}

fn pg_error_status(error: PgError) -> Status {
    log::error!("Failed to write OTLP logs: {error}");
    let connection_error = error.is_closed()
        || error
            .source()
            .and_then(|cause| cause.downcast_ref::<io::Error>())
            .is_some_and(|cause| {
                matches!(
                    cause.kind(),
                    io::ErrorKind::ConnectionRefused
                        | io::ErrorKind::ConnectionReset
                        | io::ErrorKind::ConnectionAborted
                        | io::ErrorKind::NotConnected
                        | io::ErrorKind::BrokenPipe
                        | io::ErrorKind::TimedOut
                        | io::ErrorKind::UnexpectedEof
                        | io::ErrorKind::HostUnreachable
                        | io::ErrorKind::NetworkUnreachable
                )
            });
    if connection_error
        || error
            .code()
            .is_some_and(|code| is_retryable_sqlstate(code.code()))
    {
        return Status::unavailable("DB unavailable");
    }

    Status::internal("DB error")
}

fn is_retryable_sqlstate(code: &str) -> bool {
    matches!(
        code,
        "08000" | "08001" | "08003" | "08006" // Connection failures
        | "40001" | "40P01" // Serialization failure or deadlock
        | "53300" // Too many connections
        | "57P01" | "57P02" | "57P03" // Shutdown or startup
    )
}

struct ResourceBatch {
    logs: Vec<PgLogRecord>,
    service_name: Option<String>,
    resource: Option<Value>,
    scope_names: Vec<Option<String>>,
    scopes: Vec<Option<Value>>,
    scope_indices: Vec<i32>,
}

fn resource_batch(
    resource_logs: &ResourceLogs,
    rejected_log_records: &mut i64,
) -> Option<ResourceBatch> {
    let mut logs = Vec::new();
    let mut scope_names = Vec::new();
    let mut scopes = Vec::new();
    let mut scope_indices = Vec::new();
    for scope_logs in &resource_logs.scope_logs {
        let (scope_name, scope) = scope_metadata(scope_logs);
        scope_names.push(scope_name);
        scopes.push(scope);
        let scope_index = scopes.len() as i32;
        for log in &scope_logs.log_records {
            match PgLogRecord::try_from(log) {
                Ok(record) => {
                    logs.push(record);
                    scope_indices.push(scope_index);
                }
                Err(_) => *rejected_log_records += 1,
            }
        }
    }

    if logs.is_empty() {
        return None;
    }

    let (service_name, resource) = resource_metadata(resource_logs);

    Some(ResourceBatch {
        logs,
        service_name,
        resource,
        scope_names,
        scopes,
        scope_indices,
    })
}

/// Splits `service.name` from the remaining resource attributes.
fn resource_metadata(resource_logs: &ResourceLogs) -> (Option<String>, Option<Value>) {
    let Some(resource) = &resource_logs.resource else {
        return (None, None);
    };
    let mut service_name = None;
    let mut attributes = Vec::new();
    for item in &resource.attributes {
        let name = item.value.as_ref().and_then(|value| match &value.value {
            Some(any_value::Value::StringValue(name)) if item.key == SERVICE_NAME_KEY => {
                Some(non_empty_text(name))
            }
            _ => None,
        });
        match name {
            Some(name) => service_name = service_name.or(name),
            None => attributes.push(item.clone()),
        }
    }
    let attributes = convert_keyvalues_map(&attributes);
    (
        service_name,
        (!attributes.is_empty()).then_some(Value::Object(attributes)),
    )
}

/// Splits the scope name from the remaining scope metadata, which is only kept when present.
fn scope_metadata(scope_logs: &ScopeLogs) -> (Option<String>, Option<Value>) {
    let mut metadata = serde_json::Map::new();
    let mut scope_name = None;
    if let Some(scope) = &scope_logs.scope {
        scope_name = non_empty_text(&scope.name);
        if !scope.version.is_empty() {
            metadata.insert("version".into(), json!(sanitize_pg_text(&scope.version)));
        }
        let attributes = convert_keyvalues_map(&scope.attributes);
        if !attributes.is_empty() {
            metadata.insert("attributes".into(), Value::Object(attributes));
        }
        if scope.dropped_attributes_count > 0 {
            metadata.insert(
                "dropped_attributes_count".into(),
                json!(scope.dropped_attributes_count),
            );
        }
    }
    if !scope_logs.schema_url.is_empty() {
        metadata.insert(
            "schema_url".into(),
            json!(sanitize_pg_text(&scope_logs.schema_url)),
        );
    }
    (
        scope_name,
        (!metadata.is_empty()).then_some(Value::Object(metadata)),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::opentelemetry::proto::{
        common::v1::{AnyValue, InstrumentationScope, KeyValue, any_value},
        logs::v1::LogRecord,
        resource::v1::Resource,
    };

    #[test]
    fn distinguishes_temporary_database_failures_from_permanent_errors() {
        assert_eq!(
            pool_error_status(PoolError::Closed).code(),
            tonic::Code::Unavailable
        );
        assert_eq!(
            pool_error_status(PoolError::NoRuntimeSpecified).code(),
            tonic::Code::Internal
        );

        for code in ["08006", "40001", "40P01", "53300", "57P01", "57P03"] {
            assert!(
                is_retryable_sqlstate(code),
                "expected {code} to be retryable"
            );
        }
        for code in ["08P01", "28P01", "42883", "42P01"] {
            assert!(
                !is_retryable_sqlstate(code),
                "expected {code} to be permanent"
            );
        }
    }

    #[test]
    fn keeps_logs_grouped_by_resource_across_scopes() {
        let scope = |body: &str| ScopeLogs {
            scope: Some(InstrumentationScope {
                name: body.into(),
                ..Default::default()
            }),
            log_records: vec![LogRecord {
                time_unix_nano: 1,
                body: Some(AnyValue {
                    value: Some(any_value::Value::StringValue(body.into())),
                }),
                ..Default::default()
            }],
            ..Default::default()
        };
        let resource = |service: &str| Resource {
            attributes: vec![KeyValue {
                key: "service.name".into(),
                value: Some(AnyValue {
                    value: Some(any_value::Value::StringValue(service.into())),
                }),
                ..Default::default()
            }],
            ..Default::default()
        };

        let request = ExportLogsServiceRequest {
            resource_logs: vec![
                ResourceLogs {
                    resource: Some(resource("first")),
                    scope_logs: vec![scope("one"), scope("two")],
                    ..Default::default()
                },
                ResourceLogs {
                    resource: Some(resource("second")),
                    scope_logs: vec![
                        scope("three"),
                        ScopeLogs {
                            log_records: vec![LogRecord::default()],
                            ..Default::default()
                        },
                    ],
                    ..Default::default()
                },
                ResourceLogs {
                    scope_logs: vec![ScopeLogs {
                        scope: None,
                        ..scope("four")
                    }],
                    ..Default::default()
                },
                ResourceLogs {
                    resource: Some(resource("empty")),
                    ..Default::default()
                },
            ],
        };

        let mut rejected_log_records = 0;
        let batches: Vec<_> = request
            .resource_logs
            .iter()
            .filter_map(|resource| resource_batch(resource, &mut rejected_log_records))
            .collect();
        let scope_names = batches
            .iter()
            .flat_map(|batch| {
                batch
                    .scope_indices
                    .iter()
                    .map(|&index| batch.scope_names[index as usize - 1].as_deref())
            })
            .collect::<Vec<_>>();
        assert_eq!(scope_names, [Some("one"), Some("two"), Some("three"), None]);
        let batches: Vec<_> = batches
            .into_iter()
            .map(|batch| (batch.logs.len(), batch.service_name, batch.resource))
            .collect();
        assert_eq!(rejected_log_records, 1);

        assert_eq!(
            batches,
            vec![
                (2, Some("first".to_string()), None),
                (1, Some("second".to_string()), None),
                (1, None, None),
            ]
        );
    }

    fn string_kv(key: &str, value: &str) -> KeyValue {
        KeyValue {
            key: key.into(),
            value: Some(AnyValue {
                value: Some(any_value::Value::StringValue(value.into())),
            }),
            ..Default::default()
        }
    }

    fn logs_with(resource: Option<Resource>, scope: Option<InstrumentationScope>) -> ResourceLogs {
        ResourceLogs {
            resource,
            scope_logs: vec![ScopeLogs {
                scope,
                log_records: vec![LogRecord {
                    time_unix_nano: 1,
                    event_name: "page_view".into(),
                    body: Some(AnyValue {
                        value: Some(any_value::Value::StringValue("beacon".into())),
                    }),
                    ..Default::default()
                }],
                ..Default::default()
            }],
            ..Default::default()
        }
    }

    #[test]
    fn splits_service_name_from_other_resource_attributes() {
        let mut rejected = 0;
        let attrs = |kvs: Vec<KeyValue>| {
            Some(Resource {
                attributes: kvs,
                ..Default::default()
            })
        };

        let service_only = resource_batch(
            &logs_with(attrs(vec![string_kv("service.name", "web")]), None),
            &mut rejected,
        )
        .unwrap();
        assert_eq!(service_only.service_name.as_deref(), Some("web"));
        assert_eq!(service_only.resource, None);
        assert_eq!(rejected, 0);

        let rich = resource_batch(
            &logs_with(
                attrs(vec![
                    string_kv("host.name", "node-1"),
                    string_kv("service.name", "api"),
                ]),
                None,
            ),
            &mut rejected,
        )
        .unwrap();
        assert_eq!(rich.service_name.as_deref(), Some("api"));
        assert_eq!(rich.resource, Some(json!({"host.name": "node-1"})));

        let unnamed = resource_batch(
            &logs_with(attrs(vec![string_kv("service.name", "")]), None),
            &mut rejected,
        )
        .unwrap();
        assert_eq!(unnamed.service_name, None);
        assert_eq!(unnamed.resource, None);
    }

    #[test]
    fn keeps_scope_metadata_only_when_present() {
        let mut rejected = 0;
        let name_only = resource_batch(
            &logs_with(
                None,
                Some(InstrumentationScope {
                    name: "logger".into(),
                    ..Default::default()
                }),
            ),
            &mut rejected,
        )
        .unwrap();
        assert_eq!(name_only.scope_names, vec![Some("logger".to_string())]);
        assert_eq!(name_only.scopes, vec![None]);

        let full = resource_batch(
            &logs_with(
                None,
                Some(InstrumentationScope {
                    name: "logger".into(),
                    version: "1.0".into(),
                    attributes: vec![string_kv("k", "v")],
                    dropped_attributes_count: 2,
                }),
            ),
            &mut rejected,
        )
        .unwrap();
        assert_eq!(
            full.scopes,
            vec![Some(json!({
                "version": "1.0",
                "attributes": {"k": "v"},
                "dropped_attributes_count": 2,
            }))]
        );
        assert_eq!(rejected, 0);
    }

    #[test]
    fn replaces_nul_characters_in_resource_and_scope_metadata() {
        let resource_logs = ResourceLogs {
            resource: Some(Resource {
                attributes: vec![
                    string_kv("service.name", "web\0beacon"),
                    string_kv("host.\0name", "no\0de"),
                ],
                ..Default::default()
            }),
            scope_logs: vec![ScopeLogs {
                scope: Some(InstrumentationScope {
                    name: "scope\0name".into(),
                    version: "1.\00".into(),
                    attributes: vec![KeyValue {
                        key: "sk\0".into(),
                        value: Some(AnyValue {
                            value: Some(any_value::Value::StringValue("sv\0".into())),
                        }),
                        ..Default::default()
                    }],
                    ..Default::default()
                }),
                schema_url: "https://example.com/\0schema".into(),
                log_records: vec![LogRecord {
                    time_unix_nano: 1,
                    body: Some(AnyValue {
                        value: Some(any_value::Value::StringValue("ok".into())),
                    }),
                    ..Default::default()
                }],
            }],
            ..Default::default()
        };

        let mut rejected = 0;
        let batch = resource_batch(&resource_logs, &mut rejected).unwrap();
        assert_eq!(rejected, 0);
        assert_eq!(batch.service_name.as_deref(), Some("web\u{FFFD}beacon"));
        assert_eq!(
            batch.resource,
            Some(json!({ "host.\u{FFFD}name": "no\u{FFFD}de" }))
        );
        assert_eq!(
            batch.scope_names,
            vec![Some("scope\u{FFFD}name".to_string())]
        );
        assert_eq!(
            batch.scopes,
            vec![Some(json!({
                "version": "1.\u{FFFD}0",
                "attributes": { "sk\u{FFFD}": "sv\u{FFFD}" },
                "schema_url": "https://example.com/\u{FFFD}schema",
            }))]
        );
    }
}
