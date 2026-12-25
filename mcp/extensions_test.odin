package mcp

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(private)
_extension_payload :: proc(id: string, method: string, capabilities: string, extra_params: string = "") -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
	strings.write_string(&b, id)
	strings.write_string(&b, `,"method":`)
	json_escape_string(&b, method)
	strings.write_string(&b, `,"params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":`)
	strings.write_string(&b, capabilities)
	strings.write_byte(&b, '}')
	strings.write_string(&b, extra_params)
	strings.write_string(&b, `}}`)
	return strings.to_string(b)
}

@(private)
_extension_dispatch :: proc(s: ^Server, payload: string) -> (string, Dispatch_Status) {
	ctx := Request_Context{allocator = context.temp_allocator}
	return dispatch(s, transmute([]u8)payload, &ctx)
}

@(private)
_Mrtr_State :: struct {
	calls:       int,
	saw_response: bool,
	saw_state:   bool,
}

@(private)
_mrtr_handler :: proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result {
	state := cast(^_Mrtr_State)ctx.tool_user_data
	state.calls += 1
	if ctx.input_responses != nil {
		response, ok := request_input_response(ctx, "confirm")
		response_obj, response_ok := response.(json.Object)
		content, content_ok := response_obj["content"].(json.Object)
		count, count_ok := content["count"].(json.Integer)
		state.saw_response = ok && response_ok && content_ok && count_ok && i64(count) == 3
		state.saw_state = ctx.request_state == "opaque"
		return tool_ok("done", ctx.allocator)
	}
	result, ok := tool_input_required(`{"confirm":{"method":"elicitation/create","params":{"mode":"form","message":"Continue?","requestedSchema":{"type":"object"}}}}`, "opaque", ctx.allocator)
	if !ok { return tool_error(.Internal, "invalid MRTR result", ctx.allocator) }
	return result
}

@(private)
_state_only_handler :: proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result {
	result, ok := tool_input_required("", "retry-token", ctx.allocator)
	if !ok { return tool_error(.Internal, "invalid MRTR result", ctx.allocator) }
	return result
}

@(test)
mrtr_input_required_retry_capabilities_and_legacy_rejection :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	_, ok := tool_input_required("", "", context.temp_allocator)
	testing.expect(t, !ok)
	_, ok = tool_input_required(`[]`, "state", context.temp_allocator)
	testing.expect(t, !ok)

	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "mrtr", version = "1"}, context.allocator), Init_Error.None)
	defer destroy(&s)
	state: _Mrtr_State
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "confirm", input_schema = `{"type":"object"}`},
		request_handler = _mrtr_handler,
		user_data = &state,
	}), Registration_Error.None)
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "state", input_schema = `{"type":"object"}`},
		request_handler = _state_only_handler,
	}), Registration_Error.None)

	legacy := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"confirm","arguments":{}}}`
	legacy_response, legacy_status := _extension_dispatch(&s, legacy)
	testing.expect_value(t, legacy_status, Dispatch_Status.Ok)
	_expect_fragments(t, legacy_response, []string{`"code":-32603`, `"input_required requires the modern protocol"`})

	missing := _extension_payload("2", "tools/call", `{}`, `,"name":"confirm","arguments":{}`)
	missing_response, _ := _extension_dispatch(&s, missing)
	_expect_fragments(t, missing_response, []string{
		`"code":-32021`,
		`"requiredCapabilities":{"elicitation":{}}`,
	})

	initial := _extension_payload("3", "tools/call", `{"elicitation":{}}`, `,"name":"confirm","arguments":{}`)
	initial_response, _ := _extension_dispatch(&s, initial)
	_expect_fragments(t, initial_response, []string{
		`"resultType":"input_required"`,
		`"inputRequests":{"confirm":`,
		`"method":"elicitation/create"`,
		`"requestState":"opaque"`,
	})
	testing.expect(t, !strings.contains(initial_response, `"isError"`))

	retry := _extension_payload("4", "tools/call", `{"elicitation":{}}`, `,"name":"confirm","arguments":{},"inputResponses":{"confirm":{"action":"accept","content":{"count":3}}},"requestState":"opaque"`)
	retry_response, _ := _extension_dispatch(&s, retry)
	_expect_fragments(t, retry_response, []string{`"resultType":"complete"`, `"text":"done"`})
	testing.expect(t, state.saw_response, "handler must receive exact raw inputResponses values")
	testing.expect(t, state.saw_state, "handler must receive echoed requestState")
	testing.expect_value(t, state.calls, 4)

	malformed := _extension_payload("5", "tools/call", `{"elicitation":{}}`, `,"name":"confirm","arguments":{},"inputResponses":"wrong"`)
	malformed_response, _ := _extension_dispatch(&s, malformed)
	_expect_fragments(t, malformed_response, []string{`"code":-32602`, `"inputResponses must be an object"`})
	testing.expect_value(t, state.calls, 4)

	bad_state := _extension_payload("6", "tools/call", `{"elicitation":{}}`, `,"name":"confirm","arguments":{},"requestState":7`)
	bad_state_response, _ := _extension_dispatch(&s, bad_state)
	testing.expect(t, strings.contains(bad_state_response, `"requestState must be a string"`))
	testing.expect_value(t, state.calls, 4)

	state_only := _extension_payload("7", "tools/call", `{}`, `,"name":"state","arguments":{}`)
	state_response, _ := _extension_dispatch(&s, state_only)
	_expect_fragments(t, state_response, []string{`"resultType":"input_required"`, `"requestState":"retry-token"`})
	testing.expect(t, !strings.contains(state_response, `"inputRequests"`))
}

@(test)
mrtr_explicit_empty_request_state_is_not_omitted :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ctx := Request_Context{allocator = context.temp_allocator, protocol = .Modern}
	response := _build_input_required_response(nil, i64(1), Tool_Result{
		kind = .Input_Required,
		has_request_state = true,
	}, &ctx)
	_expect_fragments(t, response, []string{`"resultType":"input_required"`, `"requestState":""`})
}

@(private)
_Mrtr_Invalid_Case :: struct {
	fragment: string,
	message:  string,
}

@(test)
mrtr_input_request_structure_and_deterministic_errors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	capabilities, parse_err := json.parse_string(`{"elicitation":{},"sampling":{},"roots":{}}`, parse_integers = true, allocator = context.temp_allocator)
	testing.expect_value(t, parse_err, nil)
	ctx := Request_Context{allocator = context.temp_allocator, protocol = .Modern}
	ctx.meta.client_capabilities = capabilities

	roots := _check_input_requests(`{"roots":{"method":"roots/list"}}`, &ctx)
	testing.expect(t, roots.valid, roots.message)

	cases := []_Mrtr_Invalid_Case{
		{fragment = `{"x":7}`, message = "each input request must be an object"},
		{fragment = `{"x":{}}`, message = "input request is missing method"},
		{fragment = `{"x":{"method":7}}`, message = "input request method must be a string"},
		{fragment = `{"x":{"method":"unknown"}}`, message = "unsupported input request method"},
		{fragment = `{"x":{"method":"elicitation/create","params":7}}`, message = "input request params must be an object"},
		{fragment = `{"x":{"method":"elicitation/create"}}`, message = "input request is missing params"},
		{fragment = `{"x":{"method":"sampling/createMessage"}}`, message = "input request is missing params"},
	}
	for test_case in cases {
		check := _check_input_requests(test_case.fragment, &ctx)
		testing.expect(t, !check.valid, test_case.fragment)
		testing.expect_value(t, check.message, test_case.message)
		testing.expect_value(t, check.missing_capability, "")
	}

	multiple := `{"z":7,"a":{"method":"unknown"}}`
	for _ in 0 ..< 16 {
		check := _check_input_requests(multiple, &ctx)
		testing.expect_value(t, check.message, "unsupported input request method")
	}
}
