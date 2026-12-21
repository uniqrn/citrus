package tangerine

// OTLP gRPC upstream cluster for OpenTelemetryAccessLogConfig.
#OtelCollectorGrpcCluster: {
	#name:            string | *"otel_collector_grpc"
	#cluster_name:    string | *#name
	#address:         string | *"otel-collector.observability.svc.cluster.local"
	#port:            int | *4317
	#type:            string | *"STRICT_DNS"
	#connect_timeout: string | *"1s"

	name:            #name
	type:            #type
	connect_timeout: #connect_timeout
	typed_extension_protocol_options: {
		"envoy.extensions.upstreams.http.v3.HttpProtocolOptions": {
			"@type": "type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions"
			explicit_http_config: http2_protocol_options: {}
		}
	}
	load_assignment: {
		cluster_name: #cluster_name
		endpoints: [{
			lb_endpoints: [{
				endpoint: address: socket_address: {
					address:    #address
					port_value: #port
				}
			}]
		}]
	}
	...
}

// Same cluster with CDS DiscoveryResponse `@type` attached.
#OtelCollectorGrpcCdsCluster: #OtelCollectorGrpcCluster & {
	"@type": "type.googleapis.com/envoy.config.cluster.v3.Cluster"
}
