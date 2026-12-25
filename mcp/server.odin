// server.odin — MCP server dispatch loop.
// Call server_init, register tools/resources/prompts, then server_run (blocks on stdin).
package mcp

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

BUFIO_SIZE :: 64 * 1024

// server_init prepares s for use.  Call once before registering anything.
server_init :: proc(s: ^MCPServer, name: string, version: string) {
	s.name      = name
	s.version   = version
	s.title     = ""
	s.tools     = make([dynamic]Tool)
	s.resources = make([dynamic]Resource_Def)
	s.prompts   = make([dynamic]Prompt_Def)
	s.max_message_bytes = DEFAULT_MAX_MESSAGE_BYTES
	s.instructions = ""
	s.supported_versions = nil
	s.cache_ttl_ms = 0
	s.cache_scope = .Private
	s.allocator = context.allocator
	s.arena = {}
	s.owns_config = false
	s.observer = nil
	s.task_store = nil
	s.subscriptions = nil
}

// server_set_context stores a rawptr that is forwarded to every Context_*_Handler.
server_set_context :: proc(s: ^MCPServer, ctx: rawptr) {
	s.user_context = ctx
}

// server_register_tool appends one tool to the dispatch table.
server_register_tool :: proc(s: ^MCPServer, tool: Tool) {
	append(&s.tools, tool)
}

// server_register_resource appends one resource to the dispatch table.
server_register_resource :: proc(s: ^MCPServer, res: Resource_Def) {
	append(&s.resources, res)
}

// server_register_prompt appends one prompt to the dispatch table.
server_register_prompt :: proc(s: ^MCPServer, p: Prompt_Def) {
	append(&s.prompts, p)
}

// server_run is the deprecated compatibility wrapper for serve_stdio.
// Blocks until stdin EOF or unrecoverable I/O error.
server_run :: proc(s: ^MCPServer) {
	serve_stdio(s)
}

// ── Internal helpers ──────────────────────────────────────────────────────────

@(private)
_extract_request :: proc(val: json.Value) -> (req: MCPRequest, ok: bool) {
	obj, is_obj := val.(json.Object)
	if !is_obj { return {}, false }

	rpc_val, has_rpc := obj["jsonrpc"]
	if !has_rpc { return {}, false }
	rpc_str, rpc_is_str := rpc_val.(json.String)
	if !rpc_is_str || string(rpc_str) != "2.0" { return {}, false }

	method_val, has_method := obj["method"]
	if !has_method { return {}, false }
	method_str, is_str := method_val.(json.String)
	if !is_str { return {}, false }

	req.method = string(method_str)
	req.params  = obj["params"] if "params" in obj else json.Null{}

	if id_val, has_id := obj["id"]; has_id {
		id, id_ok := _rpcid_from_json(id_val)
		if !id_ok { return {}, false }
		req.id = id
	}

	return req, true
}

@(private)
_method_not_found_response :: proc(id: RPCID, method: string) -> string {
	return build_error_response(id, ERR_METHOD_NOT_FOUND,
		fmt.tprintf("method not found: %s", method), context.temp_allocator)
}

@(private)
_dispatch_with_context :: proc(s: ^MCPServer, req: MCPRequest, ctx: ^Request_Context, subscription_acknowledged: ^bool = nil) -> (resp: string, has_resp: bool) {
	if subscription_acknowledged != nil { subscription_acknowledged^ = false }
	defer {
		if has_resp { _observer_response(s, ctx, resp) }
	}

	is_notification := req.id == nil
	ctx.request_id = req.id
	if ctx.server_user_data == nil { ctx.server_user_data = s.user_context }
	resolution := _resolve_protocol(s, req)
	if resolution.error_code != 0 {
		if is_notification { return "", false }
		if resolution.error_code == ERR_UNSUPPORTED_PROTOCOL_VERSION {
			return _build_unsupported_protocol_version_response(s, req.id, resolution.requested_version), true
		}
		return build_error_response(req.id, resolution.error_code, resolution.error_message, context.temp_allocator), true
	}

	params := _handler_number_values(req.params, ctx.allocator)

	ctx.protocol = resolution.era
	ctx.protocol_version = resolution.version
	ctx.meta = _extract_request_meta(req)
	ctx.progress_token = _extract_progress_token(req, ctx.allocator)
	_observer_request(s, ctx, req.method, ctx.raw_request, validated = true)
	era := resolution.era
	if era == .Modern && req.method == "tools/call" {
		if message := _extract_mrtr_params(req, ctx); message != "" {
			if is_notification { return "", false }
			return build_error_response(req.id, ERR_INVALID_PARAMS, message, ctx.allocator), true
		}
	}
	switch req.method {
	case "server/discover":
		if is_notification { return "", false }
		if !resolution.has_modern_metadata {
			return _method_not_found_response(req.id, req.method), true
		}
		return _handle_discover(s, req.id), true

	case "initialize":
		if is_notification { return "", false }
		if resolution.has_modern_metadata {
			return _method_not_found_response(req.id, req.method), true
		}
		return _handle_initialize(s, req.id), true

	case "notifications/initialized", "initialized":
		return "", false

	case "notifications/cancelled":
		_observer_cancelled(s, ctx, ctx.raw_request)
		if era == .Modern { _route_subscription_cancellation(s, req, ctx) }
		return "", false

	case "ping":
		if is_notification { return "", false }
		if era == .Modern {
			return _method_not_found_response(req.id, req.method), true
		}
		return build_success_response(req.id, `{}`, context.temp_allocator), true

	case "tools/list":
		if is_notification { return "", false }
		return _handle_tools_list(s, req.id, era), true

	case "tools/call":
		if is_notification { return "", false }
		return _handle_tools_call(s, req.id, params, era, ctx), true

	case "resources/list":
		if is_notification { return "", false }
		return _handle_resources_list(s, req.id, era), true

	case "resources/read":
		if is_notification { return "", false }
		return _handle_resources_read(s, req.id, params, era, ctx), true

	case "prompts/list":
		if is_notification { return "", false }
		return _handle_prompts_list(s, req.id, era), true

	case "prompts/get":
		if is_notification { return "", false }
		return _handle_prompts_get(s, req.id, params, era, ctx), true

	case "tasks/get":
		if is_notification { return "", false }
		return _handle_tasks_get(s, req.id, req.params, ctx), true

	case "tasks/update":
		if is_notification { return "", false }
		return _handle_tasks_update(s, req.id, req.params, ctx), true

	case "tasks/cancel":
		if is_notification { return "", false }
		return _handle_tasks_cancel(s, req.id, req.params, ctx), true

	case "subscriptions/listen":
		if is_notification { return "", false }
		return _handle_subscriptions_listen(s, req.id, req.params, ctx, subscription_acknowledged), true

	case:
		if is_notification { return "", false }
		return _method_not_found_response(req.id, req.method), true
	}
}

@(private)
_handle_initialize :: proc(s: ^MCPServer, id: RPCID) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"protocolVersion":"`)
	strings.write_string(&b, MCP_PROTOCOL_VERSION)
	strings.write_string(&b, `","capabilities":`)
	_write_capabilities(&b, s, .Legacy)
	strings.write_string(&b, `,"serverInfo":{"name":`)
	json_escape_string(&b, s.name)
	if s.title != "" {
		strings.write_string(&b, `,"title":`)
		json_escape_string(&b, s.title)
	}
	strings.write_string(&b, `,"version":`)
	json_escape_string(&b, s.version)
	strings.write_string(&b, `}}`)
	return build_success_response(id, strings.to_string(b), context.temp_allocator)
}

@(private)
_handle_tools_list :: proc(s: ^MCPServer, id: RPCID, era: Protocol_Era) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"tools":[`)
	for tool, i in s.tools {
		if i > 0 { strings.write_byte(&b, ',') }
		_write_tool_definition(&b, tool.defn)
	}
	strings.write_string(&b, `]}`)
	return _build_success_response(s, id, strings.to_string(b), era, true)
}

@(private)
_cancellation_tool_result :: proc(status: Cancellation_Status, allocator: runtime.Allocator) -> Tool_Result {
	if status == .Deadline_Exceeded {
		return tool_error_detail(.Timeout, .Internal, "request deadline exceeded", "", allocator)
	}
	return tool_error_detail(.Cancelled, .Protocol, "request cancelled", "", allocator)
}

@(private)
_cancellation_tool_response :: proc(s: ^MCPServer, id: RPCID, era: Protocol_Era, ctx: ^Request_Context, status: Cancellation_Status) -> string {
	result := _cancellation_tool_result(status, ctx.allocator)
	_observer_error(s, ctx, error_kind_to_rpc_code_for_era(result.error_kind, era), result.error_message, ctx.raw_request)
	ctx.tool_user_data = nil
	return _build_tool_result_response(s, id, result, era)
}

@(private)
_handle_tools_call :: proc(s: ^MCPServer, id: RPCID, params: json.Value, era: Protocol_Era, ctx: ^Request_Context) -> string {
	params_obj, is_obj := params.(json.Object)
	if !is_obj {
		return build_error_response(id, ERR_INVALID_PARAMS, "params must be an object", ctx.allocator)
	}

	name_val, has_name := params_obj["name"]
	if !has_name {
		return build_error_response(id, ERR_INVALID_PARAMS, "missing 'name' in params", ctx.allocator)
	}
	tool_name, is_str := name_val.(json.String)
	if !is_str {
		return build_error_response(id, ERR_INVALID_PARAMS, "'name' must be a string", ctx.allocator)
	}

	arguments: json.Value = json.Null{}
	if args_val, has_args := params_obj["arguments"]; has_args {
		arguments = args_val
	}

	for tool in s.tools {
		if tool.defn.name != string(tool_name) { continue }

		if s.middleware.before_tool != nil {
			hr := s.middleware.before_tool(ctx.server_user_data, tool.defn.name)
			if hr == .Abort {
				return build_error_response(id, ERR_INTERNAL_ERROR, "request aborted by middleware", ctx.allocator)
			}
		}

		ctx.tool_user_data = tool.user_data
		if status := request_cancellation_status(ctx); status != .None {
			return _cancellation_tool_response(s, id, era, ctx, status)
		}
		if failure, failed := _validate_tool_input(s, tool, arguments, ctx.allocator); failed {
			_observer_error(s, ctx, ERR_INVALID_PARAMS, failure.error_message, ctx.raw_request)
			ctx.tool_user_data = nil
			return _build_tool_result_response(s, id, failure, era)
		}
		_observer_tool(s, ctx, tool.defn.name, 0, false, ctx.raw_request, start = true)
		start := time.now()
		result: Tool_Result
		if tool.request_handler != nil {
			result = tool.request_handler(ctx, arguments)
		} else if tool.context_handler != nil {
			result = tool.context_handler(ctx.server_user_data, arguments, ctx.allocator)
		} else {
			result = tool.simple_handler(arguments, ctx.allocator)
		}
		elapsed_ms := int(time.duration_milliseconds(time.since(start)))

		if s.middleware.after_tool != nil {
			s.middleware.after_tool(ctx.server_user_data, tool.defn.name, &result, elapsed_ms)
		}
		if status := request_cancellation_status(ctx); status != .None && !result.is_error {
			result = _cancellation_tool_result(status, ctx.allocator)
		}
		result = _validate_structured_result(tool, result, ctx.allocator)
		_observer_tool(s, ctx, tool.defn.name, elapsed_ms, result.is_error, ctx.raw_request, start = false)
		if result.is_error {
			_observer_error(s, ctx, error_kind_to_rpc_code_for_era(result.error_kind, era), result.error_message, ctx.raw_request)
		}
		ctx.tool_user_data = nil
		return _build_tool_response(s, id, result, ctx)
	}

	return build_error_response(id, ERR_METHOD_NOT_FOUND,
		fmt.tprintf("unknown tool: %s", tool_name), ctx.allocator)
}

@(private)
_handle_resources_list :: proc(s: ^MCPServer, id: RPCID, era: Protocol_Era) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"resources":[`)
	for res, i in s.resources {
		if i > 0 { strings.write_byte(&b, ',') }
		_write_resource_definition(&b, res)
	}
	strings.write_string(&b, `]}`)
	return _build_success_response(s, id, strings.to_string(b), era, true)
}

@(private)
_handle_resources_read :: proc(s: ^MCPServer, id: RPCID, params: json.Value, era: Protocol_Era, ctx: ^Request_Context) -> string {
	params_obj, is_obj := params.(json.Object)
	if !is_obj {
		return build_error_response(id, ERR_INVALID_PARAMS, "params must be an object", context.temp_allocator)
	}

	uri_val, has_uri := params_obj["uri"]
	if !has_uri {
		return build_error_response(id, ERR_INVALID_PARAMS, "missing 'uri'", context.temp_allocator)
	}
	uri_str, is_str := uri_val.(json.String)
	if !is_str {
		return build_error_response(id, ERR_INVALID_PARAMS, "'uri' must be a string", context.temp_allocator)
	}
	uri := string(uri_str)

	for res in s.resources {
		if res.uri != uri { continue }

		rr: Resource_Result
		if res.context_handler != nil {
			rr = res.context_handler(ctx.server_user_data, uri, ctx.allocator)
		} else {
			rr = res.simple_handler(uri, ctx.allocator)
		}

		if rr.is_error {
			code := error_kind_to_rpc_code_for_era(rr.error_kind, era)
			return build_error_response(id, code, rr.error_message, ctx.allocator)
		}

		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"contents":[{"uri":`)
		json_escape_string(&b, uri)
		mime := rr.mime_type if rr.mime_type != "" else res.mime_type
		if mime != "" {
			strings.write_string(&b, `,"mimeType":`)
			json_escape_string(&b, mime)
		}
		if rr.kind == .Blob {
			strings.write_string(&b, `,"blob":`)
			json_escape_string(&b, rr.blob)
		} else {
			strings.write_string(&b, `,"text":`)
			json_escape_string(&b, rr.content)
		}
		_write_meta(&b, rr.meta)
		strings.write_string(&b, `}]}`)
		return _build_success_response(s, id, strings.to_string(b), era, true)
	}

	code := ERR_METHOD_NOT_FOUND
	if era == .Modern { code = ERR_INVALID_PARAMS }
	return build_error_response(id, code,
		fmt.tprintf("unknown resource: %s", uri), ctx.allocator)
}

@(private)
_handle_prompts_list :: proc(s: ^MCPServer, id: RPCID, era: Protocol_Era) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"prompts":[`)
	for p, i in s.prompts {
		if i > 0 { strings.write_byte(&b, ',') }
		strings.write_string(&b, `{"name":`)
		json_escape_string(&b, p.name)
		if p.description != "" {
			strings.write_string(&b, `,"description":`)
			json_escape_string(&b, p.description)
		}
		if len(p.arguments) > 0 {
			strings.write_string(&b, `,"arguments":[`)
			for arg, j in p.arguments {
				if j > 0 { strings.write_byte(&b, ',') }
				strings.write_string(&b, `{"name":`)
				json_escape_string(&b, arg.name)
				if arg.description != "" {
					strings.write_string(&b, `,"description":`)
					json_escape_string(&b, arg.description)
				}
				strings.write_string(&b, `,"required":`)
				strings.write_string(&b, "true" if arg.required else "false")
				strings.write_byte(&b, '}')
			}
			strings.write_byte(&b, ']')
		}
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, `]}`)
	return _build_success_response(s, id, strings.to_string(b), era, true)
}

@(private)
_handle_prompts_get :: proc(s: ^MCPServer, id: RPCID, params: json.Value, era: Protocol_Era, ctx: ^Request_Context) -> string {
	params_obj, is_obj := params.(json.Object)
	if !is_obj {
		return build_error_response(id, ERR_INVALID_PARAMS, "params must be an object", context.temp_allocator)
	}

	name_val, has_name := params_obj["name"]
	if !has_name {
		return build_error_response(id, ERR_INVALID_PARAMS, "missing 'name'", context.temp_allocator)
	}
	name_str, is_str := name_val.(json.String)
	if !is_str {
		return build_error_response(id, ERR_INVALID_PARAMS, "'name' must be a string", context.temp_allocator)
	}

	// Build args map from params.arguments object.
	args := make(map[string]string, ctx.allocator)
	if args_val, has_args := params_obj["arguments"]; has_args {
		if args_obj, is_aobj := args_val.(json.Object); is_aobj {
			for k, v in args_obj {
				if sv, ok := v.(json.String); ok {
					args[k] = string(sv)
				}
			}
		}
	}

	for p in s.prompts {
		if p.name != string(name_str) { continue }

		messages: []Prompt_Message
		if p.context_handler != nil {
			messages = p.context_handler(ctx.server_user_data, args, ctx.allocator)
		} else {
			messages = p.simple_handler(args, ctx.allocator)
		}

		b := strings.builder_make(context.temp_allocator)
		if p.description != "" {
			strings.write_string(&b, `{"description":`)
			json_escape_string(&b, p.description)
			strings.write_string(&b, `,"messages":[`)
		} else {
			strings.write_string(&b, `{"messages":[`)
		}
		for msg, i in messages {
			if i > 0 { strings.write_byte(&b, ',') }
			strings.write_string(&b, `{"role":`)
			json_escape_string(&b, msg.role)
			strings.write_string(&b, `,"content":{"type":"text","text":`)
			json_escape_string(&b, msg.content)
			strings.write_string(&b, `}}`)
		}
		strings.write_string(&b, `]}`)
		return _build_success_response(s, id, strings.to_string(b), era, false)
	}

	return build_error_response(id, ERR_METHOD_NOT_FOUND,
		fmt.tprintf("unknown prompt: %s", name_str), context.temp_allocator)
}
