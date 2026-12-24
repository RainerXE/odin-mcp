package mcp

import "base:runtime"
import "core:encoding/json"
import "core:testing"

@(private)
_Observer_State :: struct {
	requests:     int,
	validated:    int,
	tool_starts:  int,
	tool_ends:    int,
	cancelled:    int,
	errors:       int,
	responses:    int,
	redactions:   int,
	last_error:   int,
	expected:     string,
	bad_payload:  bool,
}

@(private)
_observer_check_payload :: proc(state: ^_Observer_State, payload: string) {
	if payload != state.expected { state.bad_payload = true }
}

@(private)
_observer_on_request :: proc(user_data: rawptr, event: Request_Event) {
	state := cast(^_Observer_State)user_data
	state.requests += 1
	_observer_check_payload(state, event.payload)
}

@(private)
_observer_on_validated :: proc(user_data: rawptr, event: Request_Event) {
	state := cast(^_Observer_State)user_data
	state.validated += 1
	_observer_check_payload(state, event.payload)
}

@(private)
_observer_on_tool_start :: proc(user_data: rawptr, event: Tool_Event) {
	state := cast(^_Observer_State)user_data
	state.tool_starts += 1
	_observer_check_payload(state, event.payload)
}

@(private)
_observer_on_tool_end :: proc(user_data: rawptr, event: Tool_Event) {
	state := cast(^_Observer_State)user_data
	state.tool_ends += 1
	_observer_check_payload(state, event.payload)
}

@(private)
_observer_on_cancelled :: proc(user_data: rawptr, event: Request_Event) {
	state := cast(^_Observer_State)user_data
	state.cancelled += 1
	_observer_check_payload(state, event.payload)
}

@(private)
_observer_on_error :: proc(user_data: rawptr, event: Error_Event) {
	state := cast(^_Observer_State)user_data
	state.errors += 1
	state.last_error = event.code
	_observer_check_payload(state, event.payload)
}

@(private)
_observer_on_response :: proc(user_data: rawptr, event: Response_Event) {
	state := cast(^_Observer_State)user_data
	state.responses += 1
	_observer_check_payload(state, event.payload)
}

@(private)
_observer_redact :: proc(user_data: rawptr, field: string, value: string) -> string {
	state := cast(^_Observer_State)user_data
	state.redactions += 1
	return "[redacted]"
}

@(private)
_observer_tool_handler :: proc(params: json.Value, allocator: runtime.Allocator) -> Tool_Result {
	return tool_ok("observed", allocator)
}

@(private)
_observer_dispatch :: proc(t: ^testing.T, s: ^Server, payload: string) -> Dispatch_Status {
	ctx := Request_Context{allocator = context.temp_allocator}
	_, status := dispatch(s, transmute([]u8)payload, &ctx)
	return status
}

@(test)
observer_events_and_payload_redaction :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := _Observer_State{expected = "[redacted]"}
	observer := Observer{
		user_data = &state,
		on_request = _observer_on_request,
		on_validated = _observer_on_validated,
		on_tool_start = _observer_on_tool_start,
		on_tool_end = _observer_on_tool_end,
		on_cancelled = _observer_on_cancelled,
		on_error = _observer_on_error,
		on_response = _observer_on_response,
		capture_payload = true,
		redact = _observer_redact,
	}
	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "observer", version = "1", observer = &observer}, context.allocator), Init_Error.None)
	defer destroy(&s)
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "observe", input_schema = `{"type":"object"}`},
		simple_handler = _observer_tool_handler,
	}), Registration_Error.None)

	status := _observer_dispatch(t, &s, _modern_payload("1", "tools/call", `,"name":"observe","arguments":{}`))
	testing.expect_value(t, status, Dispatch_Status.Ok)
	testing.expect_value(t, state.requests, 1)
	testing.expect_value(t, state.validated, 1)
	testing.expect_value(t, state.tool_starts, 1)
	testing.expect_value(t, state.tool_ends, 1)
	testing.expect_value(t, state.responses, 1)
	testing.expect_value(t, state.errors, 0)
	testing.expect(t, state.redactions > 0)
	testing.expect(t, !state.bad_payload, "all captured payloads must be redacted")

	status = _observer_dispatch(t, &s, _modern_payload("2", "does/not/exist"))
	testing.expect_value(t, status, Dispatch_Status.Ok)
	testing.expect_value(t, state.errors, 1)
	testing.expect_value(t, state.last_error, ERR_METHOD_NOT_FOUND)
	testing.expect_value(t, state.responses, 2)

	notification := `{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"requestId":2}}}`
	status = _observer_dispatch(t, &s, notification)
	testing.expect_value(t, status, Dispatch_Status.Notification)
	testing.expect_value(t, state.cancelled, 1)
	testing.expect_value(t, state.responses, 2)
	testing.expect(t, !state.bad_payload)
}

@(test)
observer_payload_capture_is_opt_in :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := _Observer_State{expected = ""}
	observer := Observer{
		user_data = &state,
		on_request = _observer_on_request,
		capture_payload = false,
		redact = _observer_redact,
	}
	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "observer-off", version = "1", observer = &observer}, context.allocator), Init_Error.None)
	defer destroy(&s)

	status := _observer_dispatch(t, &s, _modern_payload("1", "tools/list"))
	testing.expect_value(t, status, Dispatch_Status.Ok)
	testing.expect_value(t, state.requests, 1)
	testing.expect_value(t, state.redactions, 0)
	testing.expect(t, !state.bad_payload, "payloads must be empty when capture is disabled")
}
