use base64::{Engine as _, engine::general_purpose::STANDARD};
use postgres_types::{FromSql, ToSql};
use serde_json::Map;
use std::convert::TryFrom;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::opentelemetry::proto::{
    common::v1::{AnyValue, ArrayValue, KeyValue, any_value},
    logs::v1::LogRecord,
};

/// Mirrors the `public.log_record` composite type. Field names must match the type attributes.
#[derive(Debug, PartialEq, ToSql, FromSql)]
#[postgres(name = "log_record")]
pub struct PgLogRecord {
    ts: SystemTime,
    severity_number: i16,
    trace_flags: Option<i16>,
    event_name: Option<String>,
    severity_text: Option<String>,
    body: String,
    trace_id: Option<Vec<u8>>,
    span_id: Option<Vec<u8>>,
    attributes: Option<serde_json::Value>,
}

impl TryFrom<&LogRecord> for PgLogRecord {
    type Error = ();

    fn try_from(log: &LogRecord) -> Result<Self, Self::Error> {
        let timestamp_nanos = match log.time_unix_nano {
            0 => log.observed_time_unix_nano,
            nanos => nanos,
        };
        if timestamp_nanos == 0 {
            return Err(());
        }
        // timestamptz has microsecond precision.
        let ts = UNIX_EPOCH + Duration::from_micros(timestamp_nanos / 1_000);

        // Intentional limon invariant (stricter than OTLP): require a non-empty body
        // so empty/body-less junk records are rejected at ingestion. Structured/beacon
        // events use a short marker string (e.g. "beacon"), which compresses to ~0 in Parquet.
        let body = log
            .body
            .as_ref()
            .and_then(|body| body.value.as_ref())
            .map(|val| match val {
                any_value::Value::StringValue(message) => sanitize_pg_text(message),
                any_value::Value::IntValue(num) => num.to_string(),
                any_value::Value::DoubleValue(num) => num.to_string(),
                any_value::Value::BoolValue(flag) => flag.to_string(),
                any_value::Value::BytesValue(bytes) => encode_bytes(bytes),
                any_value::Value::ArrayValue(list) => convert_array(list).to_string(),
                any_value::Value::KvlistValue(list) => convert_keyvalues(&list.values).to_string(),
                any_value::Value::StringValueStrindex(_) => String::new(),
            })
            .filter(|body| !body.is_empty())
            .ok_or(())?;

        // OTLP: trace_id is 16 bytes and span_id is 8 bytes; all zero means invalid.
        let trace_id = (log.trace_id.len() == 16 && log.trace_id.iter().any(|&b| b != 0))
            .then(|| log.trace_id.clone());
        let span_id = (log.span_id.len() == 8 && log.span_id.iter().any(|&b| b != 0))
            .then(|| log.span_id.clone());

        // Only the lower 8 bits are W3C trace-flags.
        let masked_flags = (log.flags & 0xFF) as i16;
        let trace_flags =
            (trace_id.is_some() || span_id.is_some() || masked_flags != 0).then_some(masked_flags);

        //NOTE: SeverityNumber is defined as 0-24
        let severity_number = match log.severity_number {
            n @ 0..=24 => n as i16,
            _ => 0,
        };

        let attributes = convert_keyvalues_map(&log.attributes);

        Ok(PgLogRecord {
            ts,
            severity_number,
            trace_flags,
            event_name: non_empty_text(&log.event_name),
            severity_text: non_empty_text(&log.severity_text),
            body,
            trace_id,
            span_id,
            attributes: (!attributes.is_empty()).then(|| attributes.into()),
        })
    }
}

pub(crate) fn sanitize_pg_text(s: &str) -> String {
    if s.contains('\0') {
        s.replace('\0', "\u{FFFD}")
    } else {
        s.to_owned()
    }
}

pub(crate) fn non_empty_text(s: &str) -> Option<String> {
    (!s.is_empty()).then(|| sanitize_pg_text(s))
}

fn encode_bytes(bytes: &[u8]) -> String {
    format!("base64:{}", STANDARD.encode(bytes))
}

pub(crate) fn convert_value(value: &AnyValue) -> Option<serde_json::Value> {
    value.value.as_ref().map(|val| match val {
        any_value::Value::StringValue(s) => sanitize_pg_text(s).into(),
        any_value::Value::IntValue(num) => (*num).into(),
        any_value::Value::DoubleValue(num) if !num.is_finite() => num.to_string().into(),
        any_value::Value::DoubleValue(num) => (*num).into(),
        any_value::Value::BoolValue(flag) => (*flag).into(),
        any_value::Value::ArrayValue(list) => convert_array(list),
        any_value::Value::KvlistValue(list) => convert_keyvalues(&list.values),
        any_value::Value::BytesValue(bytes) => encode_bytes(bytes).into(),
        any_value::Value::StringValueStrindex(_) => "NotSupportedType".into(),
    })
}

fn convert_array(list: &ArrayValue) -> serde_json::Value {
    serde_json::Value::Array(
        list.values
            .iter()
            .map(|item| convert_value(item).unwrap_or_default())
            .collect(),
    )
}

pub(crate) fn convert_keyvalues_map(list: &[KeyValue]) -> Map<String, serde_json::Value> {
    let mut res = Map::new();
    list.iter().for_each(|item| {
        let val = item.value.as_ref().and_then(|value| convert_value(value));
        if let Some(v) = val {
            res.insert(sanitize_pg_text(&item.key), v);
        }
    });

    res
}

pub(crate) fn convert_keyvalues(list: &[KeyValue]) -> serde_json::Value {
    convert_keyvalues_map(list).into()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::opentelemetry::proto::common::v1::KeyValueList;
    use any_value::Value;
    use serde_json::json;

    fn string_body(s: &str) -> Option<AnyValue> {
        Some(AnyValue {
            value: Some(Value::StringValue(s.into())),
        })
    }

    fn stored_body(value: Value) -> String {
        PgLogRecord::try_from(&LogRecord {
            time_unix_nano: 1,
            body: Some(AnyValue { value: Some(value) }),
            ..Default::default()
        })
        .unwrap()
        .body
    }

    fn record(log: LogRecord) -> PgLogRecord {
        PgLogRecord::try_from(&log).unwrap()
    }

    #[test]
    fn preserves_structured_and_binary_bodies() {
        let bytes = Value::BytesValue(vec![0, 255]);
        let map = Value::KvlistValue(KeyValueList {
            values: vec![KeyValue {
                key: "payload".into(),
                value: Some(AnyValue {
                    value: Some(bytes.clone()),
                }),
                ..Default::default()
            }],
        });
        let array = Value::ArrayValue(ArrayValue {
            values: vec![
                AnyValue::default(),
                AnyValue {
                    value: Some(map.clone()),
                },
            ],
        });

        assert_eq!(stored_body(bytes), "base64:AP8=");
        assert_eq!(
            stored_body(map),
            json!({"payload": "base64:AP8="}).to_string()
        );
        assert_eq!(
            stored_body(array),
            json!([null, {"payload": "base64:AP8="}]).to_string()
        );
        assert_eq!(
            stored_body(Value::StringValue("plain text".into())),
            "plain text"
        );
    }

    #[test]
    fn replaces_nul_characters_in_text_fields_and_attributes() {
        let nested = Value::KvlistValue(KeyValueList {
            values: vec![KeyValue {
                key: "k\0ey".into(),
                value: Some(AnyValue {
                    value: Some(Value::ArrayValue(ArrayValue {
                        values: vec![AnyValue {
                            value: Some(Value::StringValue("v\0al".into())),
                        }],
                    })),
                }),
                ..Default::default()
            }],
        });
        let record = record(LogRecord {
            time_unix_nano: 1,
            event_name: "ev\0ent".into(),
            severity_text: "WA\0RN".into(),
            body: Some(AnyValue {
                value: Some(Value::StringValue("hello\0world".into())),
            }),
            attributes: vec![
                KeyValue {
                    key: "url.path".into(),
                    value: Some(AnyValue {
                        value: Some(Value::StringValue("/a\0b".into())),
                    }),
                    ..Default::default()
                },
                KeyValue {
                    key: "nested\0".into(),
                    value: Some(AnyValue {
                        value: Some(nested.clone()),
                    }),
                    ..Default::default()
                },
            ],
            ..Default::default()
        });

        assert_eq!(record.body, "hello\u{FFFD}world");
        assert_eq!(record.event_name.as_deref(), Some("ev\u{FFFD}ent"));
        assert_eq!(record.severity_text.as_deref(), Some("WA\u{FFFD}RN"));
        assert_eq!(
            record.attributes,
            Some(json!({
                "url.path": "/a\u{FFFD}b",
                "nested\u{FFFD}": { "k\u{FFFD}ey": ["v\u{FFFD}al"] },
            }))
        );
        assert_eq!(
            stored_body(nested),
            json!({ "k\u{FFFD}ey": ["v\u{FFFD}al"] }).to_string()
        );
    }

    #[test]
    fn requires_a_timestamp_and_non_empty_body() {
        let missing_body = LogRecord {
            time_unix_nano: 1,
            event_name: "page_view".into(),
            ..Default::default()
        };
        assert!(PgLogRecord::try_from(&missing_body).is_err());

        let empty_value = LogRecord {
            time_unix_nano: 1,
            body: Some(AnyValue { value: None }),
            ..Default::default()
        };
        assert!(PgLogRecord::try_from(&empty_value).is_err());

        let empty_string = LogRecord {
            time_unix_nano: 1,
            body: string_body(""),
            ..Default::default()
        };
        assert!(PgLogRecord::try_from(&empty_string).is_err());

        let missing_timestamp = LogRecord {
            body: string_body("beacon"),
            ..Default::default()
        };
        assert!(PgLogRecord::try_from(&missing_timestamp).is_err());

        assert!(PgLogRecord::try_from(&LogRecord::default()).is_err());
    }

    #[test]
    fn truncates_timestamp_to_microseconds_and_falls_back_to_observed_time() {
        let expected = UNIX_EPOCH + Duration::from_micros(1_700_000_000_123_456);
        assert_eq!(
            record(LogRecord {
                time_unix_nano: 1_700_000_000_123_456_789,
                observed_time_unix_nano: 5,
                body: string_body("msg"),
                ..Default::default()
            })
            .ts,
            expected
        );
        assert_eq!(
            record(LogRecord {
                observed_time_unix_nano: 1_700_000_000_123_456_789,
                body: string_body("msg"),
                ..Default::default()
            })
            .ts,
            expected
        );
    }

    #[test]
    fn normalizes_trace_context() {
        let valid_trace = vec![1u8; 16];
        let valid_span = vec![2u8; 8];

        let full = record(LogRecord {
            time_unix_nano: 1,
            body: string_body("msg"),
            trace_id: valid_trace.clone(),
            span_id: valid_span.clone(),
            flags: 0x101,
            ..Default::default()
        });
        assert_eq!(full.trace_id, Some(valid_trace.clone()));
        assert_eq!(full.span_id, Some(valid_span));
        assert_eq!(full.trace_flags, Some(1));

        let unsampled = record(LogRecord {
            time_unix_nano: 1,
            body: string_body("msg"),
            trace_id: valid_trace,
            ..Default::default()
        });
        assert_eq!(unsampled.trace_flags, Some(0));

        let invalid = record(LogRecord {
            time_unix_nano: 1,
            body: string_body("msg"),
            trace_id: vec![0; 16],
            span_id: vec![1; 4],
            ..Default::default()
        });
        assert_eq!(invalid.trace_id, None);
        assert_eq!(invalid.span_id, None);
        assert_eq!(invalid.trace_flags, None);

        let short = record(LogRecord {
            time_unix_nano: 1,
            body: string_body("msg"),
            trace_id: vec![1; 15],
            ..Default::default()
        });
        assert_eq!(short.trace_id, None);
    }

    #[test]
    fn keeps_severity_within_database_range() {
        let severity = |n: i32| {
            record(LogRecord {
                time_unix_nano: 1,
                body: string_body("msg"),
                severity_number: n,
                ..Default::default()
            })
            .severity_number
        };
        assert_eq!(severity(0), 0);
        assert_eq!(severity(24), 24);
        assert_eq!(severity(25), 0);
        assert_eq!(severity(-1), 0);

        let text_only = record(LogRecord {
            time_unix_nano: 1,
            body: string_body("msg"),
            severity_text: "NOTICE".into(),
            ..Default::default()
        });
        assert_eq!(text_only.severity_number, 0);
        assert_eq!(text_only.severity_text.as_deref(), Some("NOTICE"));
    }
}
