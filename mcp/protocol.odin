// protocol.odin — Dual-era MCP version negotiation and response metadata.
package mcp

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// Protocol_Resolution is the per-request protocol decision. It deliberately
// lives on the dispatch stack: discovering or initializing one client never
// changes the era used for a later request.
Protocol_Resolution :: struct {
	era:                 Protocol_Era,
	version:             string,
	requested_version:   string,
	has_modern_metadata: bool,
	error_code:          int,
	error_message:       string,
}

@(private)
_metadata_error :: proc(resolution: ^Protocol_Resolution, message: string) {
	resolution.error_code = ERR_INVALID_PARAMS
	resolution.error_message = message
}

@(private)
_valid_implementation :: proc(value: json.Value) -> bool {
	obj, is_object := value.(json.Object)
	if !is_object { return false }

	name_value, has_name := obj["name"]
	if !has_name { return false }
	name, name_is_string := name_value.(json.String)
	if !name_is_string || len(string(name)) == 0 { return false }

	version_value, has_version := obj["version"]
	if !has_version { return false }
	version, version_is_string := version_value.(json.String)
	if !version_is_string || len(string(version)) == 0 { return false }

	return true
}

@(private)
_server_supports_version :: proc(s: ^MCPServer, version: string) -> bool {
	if len(s.supported_versions) == 0 {
		return version == MCP_PROTOCOL_VERSION_MODERN || version == MCP_PROTOCOL_VERSION_LEGACY
	}
	for supported in s.supported_versions {
		if supported == version { return true }
	}
	return false
}

@(private)
_has_modern_metadata :: proc(meta: json.Object) -> bool {
	// An empty object is unambiguously not a useful legacy extension payload;
	// treat it as a malformed modern probe. Non-empty legacy extension metadata
	// remains legacy unless it uses the reserved MCP namespace.
	if len(meta) == 0 { return true }
	for key in meta {
		if strings.has_prefix(key, MCP_METADATA_PREFIX) { return true }
	}
	return false
}

// _resolve_protocol validates modern params._meta and selects semantics for
// this request only. Requests without reserved modern metadata retain the
// legacy wire format; this lets legacy and modern clients share one process.
@(private)
_resolve_protocol :: proc(s: ^MCPServer, req: MCPRequest) -> Protocol_Resolution {
	resolution := Protocol_Resolution{
		era = .Legacy,
		version = MCP_PROTOCOL_VERSION_LEGACY,
	}

	params_obj, params_are_object := req.params.(json.Object)
	if !params_are_object { return resolution }

	meta_value, has_meta := params_obj["_meta"]
	if !has_meta { return resolution }

	meta_obj, meta_is_object := meta_value.(json.Object)
	if !meta_is_object {
		resolution.has_modern_metadata = true
		_metadata_error(&resolution, "invalid _meta: expected an object")
		return resolution
	}
	if !_has_modern_metadata(meta_obj) { return resolution }
	resolution.has_modern_metadata = true

	version_value, has_version := meta_obj[MCP_PROTOCOL_VERSION_META_KEY]
	if !has_version {
		_metadata_error(&resolution, "invalid _meta: missing io.modelcontextprotocol/protocolVersion")
		return resolution
	}
	version, version_is_string := version_value.(json.String)
	if !version_is_string || len(string(version)) == 0 {
		_metadata_error(&resolution, "invalid _meta: io.modelcontextprotocol/protocolVersion must be a non-empty string")
		return resolution
	}
	resolution.requested_version = string(version)

	capabilities_value, has_capabilities := meta_obj[MCP_CLIENT_CAPABILITIES_META_KEY]
	if !has_capabilities {
		_metadata_error(&resolution, "invalid _meta: missing io.modelcontextprotocol/clientCapabilities")
		return resolution
	}
	if _, capabilities_are_object := capabilities_value.(json.Object); !capabilities_are_object {
		_metadata_error(&resolution, "invalid _meta: io.modelcontextprotocol/clientCapabilities must be an object")
		return resolution
	}

	if info_value, has_info := meta_obj[MCP_CLIENT_INFO_META_KEY]; has_info {
		if !_valid_implementation(info_value) {
			_metadata_error(&resolution, "invalid _meta: io.modelcontextprotocol/clientInfo must contain string name and version")
			return resolution
		}
	}

	if !_server_supports_version(s, resolution.requested_version) {
		resolution.error_code = ERR_UNSUPPORTED_PROTOCOL_VERSION
		resolution.error_message = "Unsupported protocol version"
		return resolution
	}

	resolution.era = .Modern
	resolution.version = resolution.requested_version
	return resolution
}

@(private)
_write_supported_versions :: proc(b: ^strings.Builder, s: ^MCPServer) {
	strings.write_byte(b, '[')
	if len(s.supported_versions) == 0 {
		json_escape_string(b, MCP_PROTOCOL_VERSION_MODERN)
		strings.write_byte(b, ',')
		json_escape_string(b, MCP_PROTOCOL_VERSION_LEGACY)
	} else {
		for version, i in s.supported_versions {
			if i > 0 { strings.write_byte(b, ',') }
			json_escape_string(b, version)
		}
	}
	strings.write_byte(b, ']')
}

@(private)
_write_capabilities :: proc(b: ^strings.Builder, s: ^MCPServer, era: Protocol_Era) {
	subscriptions := _subscription_capabilities(s)
	if era == .Legacy { subscriptions = Subscription_Capabilities{} }

	strings.write_string(b, `{"tools":{`)
	if subscriptions.tools_list_changed { strings.write_string(b, `"listChanged":true`) }
	strings.write_byte(b, '}')
	if len(s.resources) > 0 {
		strings.write_string(b, `,"resources":{`)
		first := true
		if subscriptions.resource_updates {
			_write_field_prefix(b, &first, "subscribe")
			strings.write_string(b, "true")
		}
		if subscriptions.resources_list_changed {
			_write_field_prefix(b, &first, "listChanged")
			strings.write_string(b, "true")
		}
		strings.write_byte(b, '}')
	}
	if len(s.prompts) > 0 {
		strings.write_string(b, `,"prompts":{`)
		if subscriptions.prompts_list_changed { strings.write_string(b, `"listChanged":true`) }
		strings.write_byte(b, '}')
	}
	if era == .Modern && _task_store_configured(s.task_store) {
		strings.write_string(b, `,"extensions":{`)
		json_escape_string(b, MCP_TASKS_EXTENSION)
		strings.write_string(b, `:{}}`)
	}
	strings.write_byte(b, '}')
}

@(private)
_cache_scope_name :: proc(scope: Cache_Scope) -> string {
	switch scope {
	case .Public:  return "public"
	case .Private: return "private"
	}
	return "private"
}

// _build_success_response adds modern result fields to a compact result
// object. Legacy requests use the original helper unchanged, preserving their
// wire format. All internal callers supply a JSON object fragment.
@(private)
_build_success_response :: proc(s: ^MCPServer, id: RPCID, result: string, era: Protocol_Era, cacheable: bool) -> string {
	if era == .Legacy {
		return build_success_response(id, result, context.temp_allocator)
	}

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"resultType":"complete"`)
	if cacheable {
		ttl_ms := s.cache_ttl_ms
		if ttl_ms < 0 { ttl_ms = 0 }
		strings.write_string(&b, `,"ttlMs":`)
		fmt.sbprint(&b, ttl_ms)
		strings.write_string(&b, `,"cacheScope":`)
		json_escape_string(&b, _cache_scope_name(s.cache_scope))
	}
	if len(result) > 2 {
		strings.write_byte(&b, ',')
		strings.write_string(&b, result[1:len(result)-1])
	}
	strings.write_byte(&b, '}')
	return build_success_response(id, strings.to_string(b), context.temp_allocator)
}

@(private)
_build_tool_result_response :: proc(s: ^MCPServer, id: RPCID, result: Tool_Result, era: Protocol_Era) -> string {
	fragment := _tool_result_fragment(result, context.temp_allocator)
	return _build_success_response(s, id, fragment, era, false)
}

@(private)
_build_tool_response :: proc(s: ^MCPServer, id: RPCID, result: Tool_Result, ctx: ^Request_Context) -> string {
	switch result.kind {
	case .Complete:       return _build_tool_result_response(s, id, result, ctx.protocol)
	case .Input_Required: return _build_input_required_response(s, id, result, ctx)
	case .Task:           return _build_task_create_response(s, id, result, ctx)
	}
	return build_error_response(id, ERR_INTERNAL_ERROR, "unknown tool result kind", ctx.allocator)
}

@(private)
_build_unsupported_protocol_version_response :: proc(s: ^MCPServer, id: RPCID, requested: string) -> string {
	data := strings.builder_make(context.temp_allocator)
	strings.write_string(&data, `{"supported":`)
	_write_supported_versions(&data, s)
	strings.write_string(&data, `,"requested":`)
	json_escape_string(&data, requested)
	strings.write_byte(&data, '}')
	return build_error_response_with_data(
		id,
		ERR_UNSUPPORTED_PROTOCOL_VERSION,
		"Unsupported protocol version",
		strings.to_string(data),
		context.temp_allocator,
	)
}

// _handle_discover implements the modern server/discover operation.
@(private)
_handle_discover :: proc(s: ^MCPServer, id: RPCID) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"supportedVersions":`)
	_write_supported_versions(&b, s)
	strings.write_string(&b, `,"capabilities":`)
	_write_capabilities(&b, s, .Modern)
	strings.write_string(&b, `,"_meta":{"` + MCP_SERVER_INFO_META_KEY + `":{"name":`)
	json_escape_string(&b, s.name)
	if s.title != "" {
		strings.write_string(&b, `,"title":`)
		json_escape_string(&b, s.title)
	}
	strings.write_string(&b, `,"version":`)
	json_escape_string(&b, s.version)
	strings.write_string(&b, `}}`)
	if s.instructions != "" {
		strings.write_string(&b, `,"instructions":`)
		json_escape_string(&b, s.instructions)
	}
	strings.write_byte(&b, '}')
	return _build_success_response(s, id, strings.to_string(b), .Modern, true)
}
