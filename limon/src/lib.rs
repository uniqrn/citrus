use std::{error::Error, net::SocketAddr};

use server_conf::SV_CONF;
use tokio::net::TcpListener;
use tonic::{
    codec::CompressionEncoding,
    transport::{Server, server::Router},
};
use triggered::Listener;

pub mod opentelemetry {
    pub use opentelemetry_proto::tonic as proto;
}

use opentelemetry::proto::collector::logs::v1::logs_service_server::LogsServiceServer;

mod logs_service_service;
mod pg_log_record;
use self::logs_service_service::LogsServiceService;

pub fn router(builder: Server) -> Router {
    let service =
        LogsServiceServer::new(LogsServiceService {}).accept_compressed(CompressionEncoding::Gzip);
    builder
        .trace_fn(tonic_srv::otel::request_span)
        .add_service(service)
}

pub async fn start_server(
    addr: SocketAddr,
    shutdown: Listener,
) -> Result<(), Box<dyn Error + Send + Sync>> {
    let listener = TcpListener::bind(addr).await?;
    log::info!(
        "{} {} listening on {}",
        env!("CARGO_PKG_NAME"),
        env!("CARGO_PKG_VERSION"),
        listener.local_addr()?,
    );
    tonic_srv::serve_tls(
        router(Server::builder()),
        listener,
        &SV_CONF.listen,
        shutdown,
    )
    .await?;
    Ok(())
}
