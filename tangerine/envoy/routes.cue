package tangerine

// Validated beacon route returning 204 No Content with rate limit and 1-byte body guard.
#BeaconAcceptRoute: {
	#path:                            string | *"/_beacon"
	#max_request_bytes:               int | *1
	#rate_limit_stat_prefix:          string | *"beacon_rate_limit"
	#max_tokens:                      int | *100
	#tokens_per_fill:                 int | *20
	#fill_interval:                   string | *"1s"
	#rate_limit_enabled_runtime_key:  string | *"beacon_local_rate_limit_enabled"
	#rate_limit_enforced_runtime_key: string | *"beacon_local_rate_limit_enforced"

	match: {
		path: #path
		headers: [
			{
				name: ":method"
				string_match: exact: "POST"
			},
			{
				name: "sec-fetch-site"
				string_match: exact: "same-origin"
			},
			{
				name: ":path"
				string_match: prefix: "\(#path)?p="
			},
		]
		query_parameters: [
			{
				name: "p"
				string_match: safe_regex: regex: "^.+$"
			},
			{
				name: "g"
				string_match: safe_regex: regex: "^[1-9][0-9]{0,4}$"
			},
		]
	}
	direct_response: status: 204
	response_headers_to_add: [{
		header: {
			key:   "cache-control"
			value: "no-store"
		}
	}]
	typed_per_filter_config: {
		"envoy.filters.http.local_ratelimit": {
			"@type":     "type.googleapis.com/envoy.extensions.filters.http.local_ratelimit.v3.LocalRateLimit"
			stat_prefix: #rate_limit_stat_prefix
			token_bucket: {
				max_tokens:      #max_tokens
				tokens_per_fill: #tokens_per_fill
				fill_interval:   #fill_interval
			}
			filter_enabled: {
				runtime_key: #rate_limit_enabled_runtime_key
				default_value: {
					numerator:   100
					denominator: "HUNDRED"
				}
			}
			filter_enforced: {
				runtime_key: #rate_limit_enforced_runtime_key
				default_value: {
					numerator:   100
					denominator: "HUNDRED"
				}
			}
		}
		"envoy.filters.http.filter_chain": {
			"@type": "type.googleapis.com/envoy.extensions.filters.http.filter_chain.v3.FilterChainConfigPerRoute"
			filter_chain: filters: [{
				name: "envoy.filters.http.body_size_limit"
				typed_config: {
					"@type":           "type.googleapis.com/envoy.extensions.filters.http.body_size_limit.v3.BodySizeLimit"
					max_request_bytes: #max_request_bytes
				}
			}]
		}
		"envoy.filters.http.buffer": {
			"@type": "type.googleapis.com/envoy.extensions.filters.http.buffer.v3.BufferPerRoute"
			buffer: max_request_bytes: #max_request_bytes
		}
	}
	...
}

// Catch-all route rejecting non-matching requests to /_beacon so they never fall through to upstreams.
#BeaconRejectRoute: {
	#path:   string | *"/_beacon"
	#status: int | *403

	match: path:             #path
	direct_response: status: #status
	response_headers_to_add: [{
		header: {
			key:   "cache-control"
			value: "no-store"
		}
	}]
	...
}

// Paired beacon routes (accept 204 + catch-all 403) ready to concatenate into VirtualHost.routes.
#BeaconRoutes: {
	#path:                            string | *"/_beacon"
	#max_request_bytes:               int | *1
	#rate_limit_stat_prefix:          string | *"beacon_rate_limit"
	#max_tokens:                      int | *100
	#tokens_per_fill:                 int | *20
	#fill_interval:                   string | *"1s"
	#rate_limit_enabled_runtime_key:  string | *"beacon_local_rate_limit_enabled"
	#rate_limit_enforced_runtime_key: string | *"beacon_local_rate_limit_enforced"
	#reject_status:                   int | *403

	let _cfg = {
		path:                            #path
		max_request_bytes:               #max_request_bytes
		rate_limit_stat_prefix:          #rate_limit_stat_prefix
		max_tokens:                      #max_tokens
		tokens_per_fill:                 #tokens_per_fill
		fill_interval:                   #fill_interval
		rate_limit_enabled_runtime_key:  #rate_limit_enabled_runtime_key
		rate_limit_enforced_runtime_key: #rate_limit_enforced_runtime_key
		reject_status:                   #reject_status
	}

	routes: [
		#BeaconAcceptRoute & {
			#path:                            _cfg.path
			#max_request_bytes:               _cfg.max_request_bytes
			#rate_limit_stat_prefix:          _cfg.rate_limit_stat_prefix
			#max_tokens:                      _cfg.max_tokens
			#tokens_per_fill:                 _cfg.tokens_per_fill
			#fill_interval:                   _cfg.fill_interval
			#rate_limit_enabled_runtime_key:  _cfg.rate_limit_enabled_runtime_key
			#rate_limit_enforced_runtime_key: _cfg.rate_limit_enforced_runtime_key
		},
		#BeaconRejectRoute & {
			#path:   _cfg.path
			#status: _cfg.reject_status
		},
	]
}
