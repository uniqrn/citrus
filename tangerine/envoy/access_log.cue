package tangerine

import "list"

#KeyStringValue: {
	key: string
	value: {
		string_value: string
	}
}

// Default OTel log record attributes extracted from beacon.js parameters, UA/Client Hints, and GFE GeoIP headers.
#DefaultBeaconAttributes: [
	{key: "server.address", value: string_value: "%REQ(:AUTHORITY):253%"},
	// beacon.js parameters
	{key: "url.path", value: string_value: "%QUERY_PARAM(p):256%"},
	{key: "web.view_group", value: string_value: "%QUERY_PARAM(g):8%"},
	{key: "web.nav_type", value: string_value: "%QUERY_PARAM(nav):8%"},
	{key: "web.viewport_width", value: string_value: "%QUERY_PARAM(vp):8%"},
	{key: "web.lang", value: string_value: "%QUERY_PARAM(l):8%"},
	{key: "http.referer", value: string_value: "%QUERY_PARAM(r):512%"},
	{key: "utm.source", value: string_value: "%QUERY_PARAM(utm_source):64%"},
	{key: "utm.medium", value: string_value: "%QUERY_PARAM(utm_medium):64%"},
	{key: "utm.campaign", value: string_value: "%QUERY_PARAM(utm_campaign):64%"},
	// UA / Client Hints
	{key: "user_agent.original", value: string_value: "%REQ(USER-AGENT):256%"},
	{key: "http.request.header.sec_ch_ua_platform", value: string_value: "%REQ(SEC-CH-UA-PLATFORM):32%"},
	{key: "http.request.header.sec_ch_ua_mobile", value: string_value: "%REQ(SEC-CH-UA-MOBILE):8%"},
	// GFE (Global managed L7) GeoIP header without IP
	{key: "client.geo.region", value: string_value: "%REQ(X-CLIENT-REGION):8%"},
	{key: "client.geo.subdivision", value: string_value: "%REQ(X-CLIENT-SUBDIVISION):16%"},
	{key: "client.geo.city", value: string_value: "%REQ(X-CLIENT-CITY):64%"},
]

// Shared regex patterns kept in sync between OTel and dedicated error access logs.
_#beaconRegexes: {
	#path:             string | *"/_beacon"
	#min_extra_params: int | *2
	#max_extra_params: int | *11

	path_and_params: "^\(#path)\\?p=[^&]+(?:&[^&]*){\(#min_extra_params),\(#max_extra_params)}$"
	view_group:      "^.*&g=[1-9][0-9]{0,4}(?:&.*)?$"
}

// OpenTelemetry access logger emitting validated beacon requests to OTLP gRPC.
#BeaconOtelAccessLog: {
	#path:                      string | *"/_beacon"
	#min_extra_params:          int | *2
	#max_extra_params:          int | *11
	#status_runtime_key:        string | *"beacon.log_status_code"
	#log_name:                  string | *"web_beacon"
	#buffer_flush_interval:     string | *"5s"
	#buffer_size_bytes:         int | *65536
	#cluster_name:              string | *"otel_collector_grpc"
	#body:                      string | *"beacon"
	#service_name:              string | *"web-beacon"
	#extra_resource_attributes: [...#KeyStringValue] | *[]
	#attributes:                [...#KeyStringValue] | *#DefaultBeaconAttributes
	#extra_attributes:          [...#KeyStringValue] | *[]

	let _path = #path
	let _min_extra_params = #min_extra_params
	let _max_extra_params = #max_extra_params
	let _rx = _#beaconRegexes & {
		#path:             _path
		#min_extra_params: _min_extra_params
		#max_extra_params: _max_extra_params
	}

	name: "envoy.access_loggers.open_telemetry"
	filter: and_filter: filters: [
		{
			header_filter: header: {
				name: ":path"
				string_match: prefix: "\(#path)?p="
			}
		},
		{
			header_filter: header: {
				name: ":method"
				string_match: exact: "POST"
			}
		},
		{
			status_code_filter: comparison: {
				op: "EQ"
				value: {
					default_value: 204
					runtime_key:   #status_runtime_key
				}
			}
		},
		{
			metadata_filter: {
				matcher: {
					filter: "envoy.filters.http.body_size_limit"
					path:   [{key: "details"}]
					value: present_match: true
					invert: true
				}
				match_if_key_not_found: true
			}
		},
		{
			header_filter: header: {
				name: ":path"
				string_match: safe_regex: regex: _rx.path_and_params
			}
		},
		{
			header_filter: header: {
				name: ":path"
				string_match: safe_regex: regex: _rx.view_group
			}
		},
	]
	typed_config: {
		"@type":               "type.googleapis.com/envoy.extensions.access_loggers.open_telemetry.v3.OpenTelemetryAccessLogConfig"
		log_name:              #log_name
		buffer_flush_interval: #buffer_flush_interval
		buffer_size_bytes:     #buffer_size_bytes
		grpc_service: envoy_grpc: cluster_name: #cluster_name
		body: string_value: #body
		disable_builtin_labels: true
		resource_attributes: values: list.Concat([
			[{key: "service.name", value: string_value: #service_name}],
			#extra_resource_attributes,
		])
		attributes: values: list.Concat([
			#attributes,
			#extra_attributes,
		])
	}
	...
}

// Dedicated JSON file access logger for rejected/malformed beacon requests.
// Mutually exclusive with #BeaconOtelAccessLog so beacon errors stay separated from normal access logs.
#BeaconErrorAccessLog: {
	#path:               string | *"/_beacon"
	#min_extra_params:   int | *2
	#max_extra_params:   int | *11
	#status_runtime_key: string | *"beacon.error_log_status_code"
	#error_log_path:     string | *"/var/log/envoy/beacon_error.log"

	let _path = #path
	let _min_extra_params = #min_extra_params
	let _max_extra_params = #max_extra_params
	let _rx = _#beaconRegexes & {
		#path:             _path
		#min_extra_params: _min_extra_params
		#max_extra_params: _max_extra_params
	}

	name: "envoy.access_loggers.file"
	filter: and_filter: filters: [
		{
			header_filter: header: {
				name: ":path"
				string_match: prefix: #path
			}
		},
		{
			or_filter: filters: [
				{
					status_code_filter: comparison: {
						op: "NE"
						value: {
							default_value: 204
							runtime_key:   #status_runtime_key
						}
					}
				},
				{
					metadata_filter: {
						matcher: {
							filter: "envoy.filters.http.body_size_limit"
							path:   [{key: "details"}]
							value: present_match: true
						}
						match_if_key_not_found: false
					}
				},
				{
					header_filter: header: {
						name: ":path"
						string_match: safe_regex: regex: _rx.path_and_params
						invert_match: true
					}
				},
				{
					header_filter: header: {
						name: ":path"
						string_match: safe_regex: regex: _rx.view_group
						invert_match: true
					}
				},
			]
		},
	]
	typed_config: {
		"@type": "type.googleapis.com/envoy.extensions.access_loggers.file.v3.FileAccessLog"
		path:    #error_log_path
		log_format: json_format: {
			start_time:            "%START_TIME%"
			authority:             "%REQ(:AUTHORITY):253%"
			method:                "%REQ(:METHOD):16%"
			path:                  "%REQ(:PATH):256%"
			status:                "%RESPONSE_CODE%"
			response_flags:        "%RESPONSE_FLAGS%"
			response_code_details: "%RESPONSE_CODE_DETAILS%"
			sec_fetch_site:        "%REQ(SEC-FETCH-SITE):32%"
			content_length:        "%REQ(CONTENT-LENGTH):16%"
			bytes_received:        "%BYTES_RECEIVED%"
			body_size_limit:       "%DYNAMIC_METADATA(envoy.filters.http.body_size_limit:details)%"
			x_forwarded_for:       "%REQ(X-FORWARDED-FOR):128%"
			user_agent:            "%REQ(USER-AGENT):256%"
		}
	}
	...
}

// Access log filter to attach to normal access loggers so beacon traffic is excluded.
#ExcludeBeaconAccessLogFilter: {
	#path: string | *"/_beacon"

	header_filter: header: {
		name: ":path"
		string_match: prefix: #path
		invert_match: true
	}
	...
}

// Convenience bundle expanding both OTel and dedicated error access logs with shared parameters.
#BeaconAccessLogs: {
	#path:                      string | *"/_beacon"
	#min_extra_params:          int | *2
	#max_extra_params:          int | *11
	#cluster_name:              string | *"otel_collector_grpc"
	#log_name:                  string | *"web_beacon"
	#service_name:              string | *"web-beacon"
	#body:                      string | *"beacon"
	#buffer_flush_interval:     string | *"5s"
	#buffer_size_bytes:         int | *65536
	#error_log_path:            string | *"/var/log/envoy/beacon_error.log"
	#extra_resource_attributes: [...#KeyStringValue] | *[]
	#attributes:                [...#KeyStringValue] | *#DefaultBeaconAttributes
	#extra_attributes:          [...#KeyStringValue] | *[]

	let _cfg = {
		path:                      #path
		min_extra_params:          #min_extra_params
		max_extra_params:          #max_extra_params
		cluster_name:              #cluster_name
		log_name:                  #log_name
		service_name:              #service_name
		body:                      #body
		buffer_flush_interval:     #buffer_flush_interval
		buffer_size_bytes:         #buffer_size_bytes
		error_log_path:            #error_log_path
		extra_resource_attributes: #extra_resource_attributes
		attributes:                #attributes
		extra_attributes:          #extra_attributes
	}

	access_logs: [
		#BeaconOtelAccessLog & {
			#path:                      _cfg.path
			#min_extra_params:          _cfg.min_extra_params
			#max_extra_params:          _cfg.max_extra_params
			#cluster_name:              _cfg.cluster_name
			#log_name:                  _cfg.log_name
			#service_name:              _cfg.service_name
			#body:                      _cfg.body
			#buffer_flush_interval:     _cfg.buffer_flush_interval
			#buffer_size_bytes:         _cfg.buffer_size_bytes
			#extra_resource_attributes: _cfg.extra_resource_attributes
			#attributes:                _cfg.attributes
			#extra_attributes:          _cfg.extra_attributes
		},
		#BeaconErrorAccessLog & {
			#path:             _cfg.path
			#min_extra_params: _cfg.min_extra_params
			#max_extra_params: _cfg.max_extra_params
			#error_log_path:   _cfg.error_log_path
		},
	]
}
