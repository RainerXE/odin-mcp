package mcp

import "base:runtime"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"

@(private)
_api_test_handler :: proc(params: json.Value, allocator: runtime.Allocator) -> Tool_Result {
	return tool_ok("ok", allocator)
}

@(private)
_Api_Handler_State :: struct {
	called:          bool,
	saw_modern:      bool,
	saw_client:      bool,
	saw_server_data: bool,
	saw_tool_data:   bool,
	saw_host_data:   bool,
}

@(private)
_api_request_handler :: proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result {
	state := cast(^_Api_Handler_State)ctx.tool_user_data
	state.called = true
	state.saw_modern = ctx.protocol == .Modern && ctx.protocol_version == MCP_PROTOCOL_VERSION_MODERN
	state.saw_client = ctx.meta.client_info.name == "test-client" && ctx.meta.client_info.version == "1.0"
	state.saw_server_data = ctx.server_user_data == ctx.tool_user_data
	state.saw_tool_data = state != nil
	state.saw_host_data = ctx.host_user_data == ctx.tool_user_data
	return tool_ok("request-ok", ctx.allocator)
}

@(test)
explicit_dispatch_uses_host_context_and_restores_allocator :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: Server
	err := init(&s, Server_Config{name = "explicit", version = "1.0"}, context.allocator)
	testing.expect_value(t, err, Init_Error.None)
	defer destroy(&s)

	state: _Api_Handler_State
	s.user_context = &state
	register_err := register_tool(&s, Tool{
		defn = ToolDefinition{name = "request", input_schema = `{"type":"object"}`},
		request_handler = _api_request_handler,
		user_data = &state,
	})
	testing.expect_value(t, register_err, Registration_Error.None)

	request_arena: runtime.Arena
	arena_err := runtime.arena_init(&request_arena, 64 * 1024, context.allocator)
	testing.expect_value(t, arena_err, nil)
	defer runtime.arena_destroy(&request_arena)
	ctx := Request_Context{
		allocator = runtime.arena_allocator(&request_arena),
		server_user_data = &state,
		host_user_data = &state,
	}
	previous_temp := context.temp_allocator
	payload := _modern_payload("7", "tools/call", `,"name":"request","arguments":{}`)
	response, status := dispatch(&s, transmute([]u8)payload, &ctx)
	testing.expect_value(t, status, Dispatch_Status.Ok)
	testing.expect(t, strings.contains(response, "request-ok"), response)
	testing.expect(t, strings.contains(response, `"resultType":"complete"`), response)
	testing.expect(t, state.called)
	testing.expect(t, state.saw_modern)
	testing.expect(t, state.saw_client)
	testing.expect(t, state.saw_server_data)
	testing.expect(t, state.saw_tool_data)
	testing.expect(t, state.saw_host_data)
	testing.expect(t, previous_temp == context.temp_allocator, "dispatch must restore the caller temp allocator")
	testing.expect_value(t, ctx.protocol, Protocol_Era.Modern)
	testing.expect_value(t, ctx.request_id.(i64), i64(7))
}

@(test)
explicit_servers_are_independent_and_destroy_releases_arena :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	first: Server
	second: Server
	testing.expect_value(t, init(&first, Server_Config{name = "first", version = "1"}, mem.tracking_allocator(&track)), Init_Error.None)
	testing.expect_value(t, init(&second, Server_Config{name = "second", version = "1"}, mem.tracking_allocator(&track)), Init_Error.None)
	defer destroy(&first)
	defer destroy(&second)

	testing.expect_value(t, register_tool(&first, Tool{
		defn = ToolDefinition{name = "first-tool", input_schema = `{"type":"object"}`},
		simple_handler = _api_test_handler,
	}), Registration_Error.None)
	testing.expect_value(t, register_tool(&second, Tool{
		defn = ToolDefinition{name = "second-tool", input_schema = `{"type":"object"}`},
		simple_handler = _api_test_handler,
	}), Registration_Error.None)

	first_ctx := Request_Context{allocator = context.temp_allocator}
	first_response, first_status := dispatch(&first, transmute([]u8)_modern_payload("1", "tools/list"), &first_ctx)
	testing.expect_value(t, first_status, Dispatch_Status.Ok)
	testing.expect(t, strings.contains(first_response, "first-tool"))
	testing.expect(t, !strings.contains(first_response, "second-tool"))
	second_ctx := Request_Context{allocator = context.temp_allocator}
	second_response, second_status := dispatch(&second, transmute([]u8)_modern_payload("2", "tools/list"), &second_ctx)
	testing.expect_value(t, second_status, Dispatch_Status.Ok)
	testing.expect(t, strings.contains(second_response, "second-tool"))
	testing.expect(t, !strings.contains(second_response, "first-tool"))

	destroy(&first)
	destroy(&second)
	testing.expect_value(t, track.current_memory_allocated, i64(0))
}

@(test)
checked_registration_copies_definitions_and_rejects_invalid_inputs :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "copy", version = "1"}, context.allocator), Init_Error.None)
	defer destroy(&s)

	name_bytes := make([]u8, len("mutable"), context.allocator)
	copy(name_bytes, "mutable")
	defer delete(name_bytes)
	name := string(name_bytes)
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = name, input_schema = `{"type":"object"}`},
		simple_handler = _api_test_handler,
	}), Registration_Error.None)
	name_bytes[0] = 'X'
	testing.expect_value(t, s.tools[0].defn.name, "mutable")

	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "large-schema", input_schema = `{"type":"object","minimum":9007199254740993}`},
		simple_handler = _api_test_handler,
	}), Registration_Error.None)
	testing.expect(t, strings.contains(s.tools[1].defn.input_schema, "9007199254740993"))

	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "mutable", input_schema = `{"type":"object"}`},
		simple_handler = _api_test_handler,
	}), Registration_Error.Duplicate_Name)
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "bad-schema", input_schema = `{"type":}`},
		simple_handler = _api_test_handler,
	}), Registration_Error.Invalid_Schema)
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "no-handler", input_schema = `{"type":"object"}`},
	}), Registration_Error.Invalid_Handler)

	legacy: MCPServer
	server_init(&legacy, "legacy", "1")
	defer destroy(&legacy)
	testing.expect_value(t, register_tool(&legacy, Tool{
		defn = ToolDefinition{name = "legacy-tool", input_schema = `{"type":"object"}`},
		simple_handler = _api_test_handler,
	}), Registration_Error.Invalid_Lifecycle)
}

@(test)
dispatch_reports_parse_errors_notifications_and_invalid_context :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "errors", version = "1"}, context.allocator), Init_Error.None)
	defer destroy(&s)
	ctx := Request_Context{allocator = context.temp_allocator}

	parse_input := "{"
	parse_response, parse_status := dispatch(&s, transmute([]u8)parse_input, &ctx)
	testing.expect_value(t, parse_status, Dispatch_Status.Ok)
	testing.expect(t, strings.contains(parse_response, `"code":-32700`))

	notification_input := `{"jsonrpc":"2.0","method":"notifications/initialized"}`
	notification, notification_status := dispatch(&s, transmute([]u8)notification_input, &ctx)
	testing.expect_value(t, notification_status, Dispatch_Status.Notification)
	testing.expect_value(t, notification, "")

	_, invalid_status := dispatch(&s, nil, nil)
	testing.expect_value(t, invalid_status, Dispatch_Status.Invalid_Context)
}

@(test)
explicit_server_does_not_retain_request_arena :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "request-lifetime", version = "1"}, mem.tracking_allocator(&track)), Init_Error.None)
	defer destroy(&s)
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "request", input_schema = `{"type":"object"}`},
		simple_handler = _api_test_handler,
	}), Registration_Error.None)

	request_arena: runtime.Arena
	testing.expect_value(t, runtime.arena_init(&request_arena, 64 * 1024, mem.tracking_allocator(&track)), nil)
	ctx := Request_Context{allocator = runtime.arena_allocator(&request_arena)}
	request := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"request","arguments":{}}}`
	response, status := dispatch(&s, transmute([]u8)request, &ctx)
	testing.expect_value(t, status, Dispatch_Status.Ok)
	testing.expect(t, strings.contains(response, "ok"))
	runtime.arena_destroy(&request_arena)

	// The server and its registrations must remain usable after the request
	// allocator and all values allocated from it have been released.
	second_arena: runtime.Arena
	testing.expect_value(t, runtime.arena_init(&second_arena, 64 * 1024, mem.tracking_allocator(&track)), nil)
	second_ctx := Request_Context{allocator = runtime.arena_allocator(&second_arena)}
	list_request := `{"jsonrpc":"2.0","id":2,"method":"tools/list"}`
	list_response, list_status := dispatch(&s, transmute([]u8)list_request, &second_ctx)
	testing.expect_value(t, list_status, Dispatch_Status.Ok)
	testing.expect(t, strings.contains(list_response, "request"))
	runtime.arena_destroy(&second_arena)

	destroy(&s)
	testing.expect_value(t, track.current_memory_allocated, i64(0))
}

@(private)
_api_test_resource_handler :: proc(uri: string, allocator: runtime.Allocator) -> Resource_Result {
	return resource_ok("ok")
}

@(test)
checked_registration_copies_resource_annotation_strings :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "annotation-copy", version = "1"}, context.allocator), Init_Error.None)
	defer destroy(&s)

	last_modified_bytes := make([]u8, len("2026-01-02T03:04:05Z"), context.allocator)
	copy(last_modified_bytes, "2026-01-02T03:04:05Z")
	defer delete(last_modified_bytes)
	last_modified := string(last_modified_bytes)
	testing.expect_value(t, register_resource(&s, Resource_Def{
		uri = "test://annotation",
		name = "Annotation",
		annotations = Content_Annotations{last_modified = last_modified},
		simple_handler = _api_test_resource_handler,
	}), Registration_Error.None)
	last_modified_bytes[0] = 'X'
	testing.expect_value(t, s.resources[0].annotations.last_modified, "2026-01-02T03:04:05Z")
}

@(private)
_Numeric_State :: struct {
	legacy_float:        bool,
	legacy_nested_float: bool,
	modern_float:      bool,
	modern_nested_float:   bool,
}

@(private)
_numeric_handler :: proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result {
	state := cast(^_Numeric_State)ctx.tool_user_data
	obj, obj_ok := params.(json.Object)
	if !obj_ok { return tool_error(.Invalid_Params, "expected object", ctx.allocator) }
	count := obj["count"]
	nested, nested_ok := obj["nested"].(json.Object)
	nested_values: json.Array
	if nested_ok {
		nested_values, _ = nested["values"].(json.Array)
	}

	if ctx.protocol == .Legacy {
		floating, floating_ok := count.(json.Float)
		state.legacy_float = floating_ok && floating == 3
		if len(nested_values) > 0 {
			nested_float, nested_float_ok := nested_values[0].(json.Float)
			state.legacy_nested_float = nested_float_ok && nested_float == 4
		}
	} else {
		floating, floating_ok := count.(json.Float)
		state.modern_float = floating_ok && floating == 3
		if len(nested_values) > 0 {
			nested_float, nested_float_ok := nested_values[0].(json.Float)
			state.modern_nested_float = nested_float_ok && nested_float == 4
		}
	}
	return tool_ok("numeric", ctx.allocator)
}

@(test)
raw_dispatch_preserves_handler_floats_and_large_ids :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "numbers", version = "1", validate_input = true}, context.allocator), Init_Error.None)
	defer destroy(&s)
	state: _Numeric_State
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "numeric", input_schema = `{"type":"object","required":["count"],"properties":{"count":{"type":"integer"}}}`},
		request_handler = _numeric_handler,
		user_data = &state,
	}), Registration_Error.None)

	legacy_request := `{"jsonrpc":"2.0","id":9007199254740993,"method":"tools/call","params":{"name":"numeric","arguments":{"count":3,"nested":{"values":[4]}}}}`
	legacy_ctx := Request_Context{allocator = context.temp_allocator}
	legacy_response, legacy_status := dispatch(&s, transmute([]u8)legacy_request, &legacy_ctx)
	testing.expect_value(t, legacy_status, Dispatch_Status.Ok)
	testing.expect(t, strings.contains(legacy_response, `"id":9007199254740993`), legacy_response)
	testing.expect(t, state.legacy_float, "legacy integer arguments must remain json.Float")
	testing.expect(t, state.legacy_nested_float, "legacy nested numbers must remain json.Float")

	modern_request := _modern_payload("9007199254740993", "tools/call", `,"name":"numeric","arguments":{"count":3,"nested":{"values":[4]}}`)
	modern_ctx := Request_Context{allocator = context.temp_allocator}
	modern_response, modern_status := dispatch(&s, transmute([]u8)modern_request, &modern_ctx)
	testing.expect_value(t, modern_status, Dispatch_Status.Ok)
	testing.expect(t, strings.contains(modern_response, `"id":9007199254740993`), modern_response)
	testing.expect(t, state.modern_float, "modern handler arguments must retain the json.Float contract")
	testing.expect(t, state.modern_nested_float, "modern nested handler numbers must retain the json.Float contract")
}
