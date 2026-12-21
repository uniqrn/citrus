use citrus_limon::start_server;
use server_conf::{SERVER_BIND, SV_CONF};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let telemetry = tonic_srv::otel::init(env!("CARGO_PKG_NAME"), SV_CONF.otel.as_ref());
    let result = tonic_srv::with_sigterm(|shutdown| start_server(*SERVER_BIND, shutdown)).await;
    telemetry.shutdown().await;
    result
}
