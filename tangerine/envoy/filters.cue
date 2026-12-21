package tangerine

// HTTP local rate limit filter (disabled globally by default; enabled per-route on /_beacon).
#LocalRateLimitFilter: {
	#stat_prefix: string | *"http_local_rate_limiter"
	#disabled:    bool | *true

	name:     "envoy.filters.http.local_ratelimit"
	disabled: #disabled
	typed_config: {
		"@type":     "type.googleapis.com/envoy.extensions.filters.http.local_ratelimit.v3.LocalRateLimit"
		stat_prefix: #stat_prefix
	}
	...
}

// HTTP filter_chain wrapper carrying body_size_limit (disabled globally by default;
// default_filter_chain keeps Envoy's standard 64KiB limit for reuse on other routes).
#BodySizeLimitFilterChainFilter: {
	#default_max_request_bytes: int | *65536
	#disabled:                  bool | *true

	name:     "envoy.filters.http.filter_chain"
	disabled: #disabled
	typed_config: {
		"@type": "type.googleapis.com/envoy.extensions.filters.http.filter_chain.v3.FilterChainConfig"
		default_filter_chain: {
			filters: [{
				name: "envoy.filters.http.body_size_limit"
				typed_config: {
					"@type":           "type.googleapis.com/envoy.extensions.filters.http.body_size_limit.v3.BodySizeLimit"
					max_request_bytes: #default_max_request_bytes
				}
			}]
		}
	}
	...
}

// HTTP buffer filter (disabled globally by default; forces body read before direct_response).
#BufferFilter: {
	#max_request_bytes: int | *1
	#disabled:          bool | *true

	name:     "envoy.filters.http.buffer"
	disabled: #disabled
	typed_config: {
		"@type":           "type.googleapis.com/envoy.extensions.filters.http.buffer.v3.Buffer"
		max_request_bytes: #max_request_bytes
	}
	...
}

// Ordered beacon guard HTTP filter chain to place before router in HttpConnectionManager.http_filters.
#BeaconGuardFilters: [
	#LocalRateLimitFilter,
	#BodySizeLimitFilterChainFilter,
	#BufferFilter,
]
