// dispatch.odin — Transport-independent, host-allocator MCP dispatch.
package mcp

import "base:runtime"
import "core:encoding/json"

// dispatch processes one raw JSON-RPC message without reading from or writing
// to a transport. Protocol failures are returned as JSON-RPC error responses
// with status .Ok. The response and all parsed values use ctx.allocator and
// remain owned by the host until that request allocator is released.
dispatch :: proc(s: ^Server, request_bytes: []u8, ctx: ^Request_Context) -> (response: string, status: Dispatch_Status) {
	if s == nil || ctx == nil || ctx.allocator.procedure == nil {
		return "", .Invalid_Context
	}

	previous_temp := context.temp_allocator
	context.temp_allocator = ctx.allocator
	defer context.temp_allocator = previous_temp

	// Request-derived values never leak into a later use of a host context.
	// Cancellation, deadline, and callback inputs remain host-owned settings.
	ctx.request_id = {}
	ctx.protocol = .Legacy
	ctx.protocol_version = ""
	ctx.meta = {}
	ctx.progress_token = ""
	ctx.tool_user_data = nil
	ctx.input_responses = nil
	ctx.request_state = ""
	ctx.raw_request = string(request_bytes)
	if ctx.server_user_data == nil { ctx.server_user_data = s.user_context }

	max_bytes := s.max_message_bytes
	if max_bytes <= 0 { max_bytes = DEFAULT_MAX_MESSAGE_BYTES }
	if len(request_bytes) > max_bytes {
		response = build_error_response({}, ERR_INVALID_REQUEST, "message exceeds maximum size", ctx.allocator)
		_observer_request(s, ctx, "", ctx.raw_request)
		_observer_response(s, ctx, response)
		return response, .Ok
	}

	value, parse_err := json.parse(request_bytes, parse_integers = true, allocator = ctx.allocator)
	if parse_err != nil {
		response = build_error_response({}, ERR_PARSE_ERROR, "JSON parse error", ctx.allocator)
		_observer_request(s, ctx, "", ctx.raw_request)
		_observer_response(s, ctx, response)
		return response, .Ok
	}

	req, extract_ok := _extract_request(value)
	if !extract_ok {
		response = build_error_response({}, ERR_INVALID_REQUEST, "invalid JSON-RPC request", ctx.allocator)
		_observer_request(s, ctx, "", ctx.raw_request)
		_observer_response(s, ctx, response)
		return response, .Ok
	}

	// Successful requests emit one receive event with the parsed method.
	_observer_request(s, ctx, req.method, ctx.raw_request)
	subscription_acknowledged := false
	resp, has_response := _dispatch_with_context(s, req, ctx, &subscription_acknowledged)
	if !has_response { return "", .Notification }
	if subscription_acknowledged { return resp, .Subscription }
	return resp, .Ok
}

// _dispatch preserves the original internal entry point for compatibility
// tests and legacy code. New hosts should call dispatch with raw bytes.
@(private)
_dispatch :: proc(s: ^MCPServer, req: MCPRequest) -> (resp: string, has_resp: bool) {
	ctx := Request_Context{
		allocator = context.temp_allocator,
		server_user_data = s.user_context,
	}
	_observer_request(s, &ctx, req.method, "")
	return _dispatch_with_context(s, req, &ctx)
}

@(private)
_extract_request_meta :: proc(req: MCPRequest) -> Request_Meta {
	meta: Request_Meta
	params, params_ok := req.params.(json.Object)
	if !params_ok { return meta }
	meta_value, has_meta := params["_meta"]
	if !has_meta { return meta }
	meta.raw = meta_value
	obj, obj_ok := meta_value.(json.Object)
	if !obj_ok { return meta }

	meta.client_capabilities = obj[MCP_CLIENT_CAPABILITIES_META_KEY]
	if info_value, has_info := obj[MCP_CLIENT_INFO_META_KEY]; has_info {
		if info, info_ok := info_value.(json.Object); info_ok {
			if name, ok := info["name"].(json.String); ok { meta.client_info.name = string(name) }
			if title, ok := info["title"].(json.String); ok { meta.client_info.title = string(title) }
			if version, ok := info["version"].(json.String); ok { meta.client_info.version = string(version) }
		}
	}
	return meta
}

// _handler_number_values preserves the original handler contract in both
// protocol eras. The raw parser keeps integers so JSON-RPC ids remain exact,
// but handlers historically received every JSON number as json.Float.
@(private)
_handler_number_values :: proc(value: json.Value, allocator: runtime.Allocator) -> json.Value {
	switch typed in value {
	case json.Integer:
		return json.Float(f64(typed))
	case json.Array:
		out := make(json.Array, len(typed), allocator)
		for item, i in typed {
			out[i] = _handler_number_values(item, allocator)
		}
		return out
	case json.Object:
		out := make(json.Object, len(typed), allocator)
		for key, item in typed {
			out[key] = _handler_number_values(item, allocator)
		}
		return out
	case json.Null, json.Float, json.Boolean, json.String:
		return value
	}
	return value
}
