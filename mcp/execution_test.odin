package mcp

import "base:runtime"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private)
_Execution_State :: struct {
	calls: int,
}

@(private)
_execution_handler :: proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result {
	state := cast(^_Execution_State)ctx.tool_user_data
	state.calls += 1
	return tool_ok("ok", ctx.allocator)
}

@(private)
_execution_register :: proc(t: ^testing.T, s: ^Server, state: ^_Execution_State) {
	testing.expect_value(t, register_tool(s, Tool{
		defn = ToolDefinition{name = "work", input_schema = `{"type":"object"}`},
		request_handler = _execution_handler,
		user_data = state,
	}), Registration_Error.None)
}

@(test)
execution_pre_cancel_and_deadline_skip_handler :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "execution", version = "1"}, context.allocator), Init_Error.None)
	defer destroy(&s)
	state: _Execution_State
	_execution_register(t, &s, &state)
	request := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"work","arguments":{}}}`

	token: Cancellation_Token
	cancellation_token_init(&token)
	cancellation_token_cancel(&token)
	cancelled_ctx := Request_Context{allocator = context.temp_allocator, cancellation = &token}
	cancelled, cancelled_status := dispatch(&s, transmute([]u8)request, &cancelled_ctx)
	testing.expect_value(t, cancelled_status, Dispatch_Status.Ok)
	testing.expect_value(t, state.calls, 0)
	_expect_fragments(t, cancelled, []string{`"isError":true`, `"kind":"cancelled"`, `"taxonomy":"protocol"`})

	deadline_ctx := Request_Context{
		allocator = context.temp_allocator,
		deadline = time.time_add(time.now(), -time.Millisecond),
	}
	deadline, deadline_status := dispatch(&s, transmute([]u8)request, &deadline_ctx)
	testing.expect_value(t, deadline_status, Dispatch_Status.Ok)
	testing.expect_value(t, state.calls, 0)
	_expect_fragments(t, deadline, []string{`"isError":true`, `"kind":"timeout"`, `"message":"request deadline exceeded"`})

	cancellation_token_init(&token)
	active_ctx := Request_Context{allocator = context.temp_allocator, cancellation = &token}
	active, active_status := dispatch(&s, transmute([]u8)request, &active_ctx)
	testing.expect_value(t, active_status, Dispatch_Status.Ok)
	testing.expect_value(t, state.calls, 1)
	testing.expect(t, strings.contains(active, `"isError":false`), active)
}

@(private)
_Progress_State :: struct {
	calls:          int,
	expected_token: string,
	token_ok:       bool,
	current:        i64,
	total:          i64,
	message:        string,
}

@(private)
_progress_callback :: proc(user_data: rawptr, token: string, current: i64, total: i64, message: string) {
	state := cast(^_Progress_State)user_data
	state.calls += 1
	state.token_ok = token == state.expected_token
	state.current = current
	state.total = total
	state.message = message
}

@(private)
_progress_handler :: proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result {
	report_progress(ctx, 1, 2, "half")
	return tool_ok("progress", ctx.allocator)
}

@(test)
execution_progress_tokens_callbacks_and_notification :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "progress", version = "1"}, context.allocator), Init_Error.None)
	defer destroy(&s)
	state := _Progress_State{expected_token = "legacy-progress"}
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "progress", input_schema = `{"type":"object"}`},
		request_handler = _progress_handler,
		user_data = &state,
	}), Registration_Error.None)

	legacy_request := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"_meta":{"progressToken":"legacy-progress"},"name":"progress","arguments":{}}}`
	legacy_ctx := Request_Context{allocator = context.temp_allocator, progress = _progress_callback, progress_user_data = &state}
	_, legacy_status := dispatch(&s, transmute([]u8)legacy_request, &legacy_ctx)
	testing.expect_value(t, legacy_status, Dispatch_Status.Ok)
	testing.expect_value(t, state.calls, 1)
	testing.expect(t, state.token_ok)
	testing.expect_value(t, state.current, i64(1))
	testing.expect_value(t, state.total, i64(2))
	testing.expect_value(t, state.message, "half")

	state = _Progress_State{expected_token = "7"}
	modern_request := `{"jsonrpc":"2.0","id":"modern","method":"tools/call","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/progressToken":7},"name":"progress","arguments":{}}}`
	modern_ctx := Request_Context{allocator = context.temp_allocator, progress = _progress_callback, progress_user_data = &state}
	_, modern_status := dispatch(&s, transmute([]u8)modern_request, &modern_ctx)
	testing.expect_value(t, modern_status, Dispatch_Status.Ok)
	testing.expect_value(t, state.calls, 1)
	testing.expect(t, state.token_ok, "numeric modern progress tokens must be converted to strings")

	state = _Progress_State{}
	no_token_ctx := Request_Context{allocator = context.temp_allocator, progress = _progress_callback, progress_user_data = &state}
	no_token_request := `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"progress","arguments":{}}}`
	_, no_token_status := dispatch(&s, transmute([]u8)no_token_request, &no_token_ctx)
	testing.expect_value(t, no_token_status, Dispatch_Status.Ok)
	testing.expect_value(t, state.calls, 0)

	notification := build_progress_notification("abc", 1, 2, "half", context.temp_allocator)
	testing.expect_value(t, notification, `{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":"abc","progress":1,"total":2,"message":"half"}}`)

	reused_ctx := Request_Context{allocator = context.temp_allocator}
	_, _ = dispatch(&s, transmute([]u8)modern_request, &reused_ctx)
	testing.expect_value(t, reused_ctx.progress_token, "7")
	invalid_payload := "{"
	_, _ = dispatch(&s, transmute([]u8)invalid_payload, &reused_ctx)
	testing.expect_value(t, reused_ctx.progress_token, "")
	testing.expect(t, reused_ctx.request_id == nil)
}

@(test)
execution_request_id_equal_preserves_json_id_types :: proc(t: ^testing.T) {
	testing.expect(t, request_id_equal(i64(7), f64(7)))
	testing.expect(t, request_id_equal(i64(9007199254740992), f64(9007199254740992)))
	testing.expect(t, !request_id_equal(i64(9007199254740993), f64(9007199254740992)))
	testing.expect(t, request_id_equal(f64(7.5), f64(7.5)))
	testing.expect(t, !request_id_equal(i64(7), string("7")))
	testing.expect(t, !request_id_equal(i64(7), f64(7.5)))
	testing.expect(t, request_id_equal(string("abc"), string("abc")))
	testing.expect(t, request_id_equal(nil, nil))
	testing.expect(t, !request_id_equal(i64(7), nil))
}

@(private)
_Cancel_State :: struct {
	started:   bool,
	observed:  bool,
	calls:     int,
	tool_ends: int,
	errors:    int,
}

@(private)
_cancel_observer_tool_end :: proc(user_data: rawptr, event: Tool_Event) {
	state := cast(^_Cancel_State)user_data
	sync.atomic_add(&state.tool_ends, 1)
}

@(private)
_cancel_observer_error :: proc(user_data: rawptr, event: Error_Event) {
	state := cast(^_Cancel_State)user_data
	sync.atomic_add(&state.errors, 1)
}

@(private)
_Cancel_Worker :: struct {
	server:   ^Server,
	token:    ^Cancellation_Token,
	state:    ^_Cancel_State,
	request:  string,
	arena:    runtime.Arena,
	ctx:      Request_Context,
	response: string,
	status:   Dispatch_Status,
}

@(private)
_cancel_handler :: proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result {
	state := cast(^_Cancel_State)ctx.tool_user_data
	state.calls += 1
	sync.atomic_store(&state.started, true)
	for _ in 0 ..< 5000 {
		if request_cancellation_requested(ctx) {
			sync.atomic_store(&state.observed, true)
			return tool_ok("handler finished", ctx.allocator)
		}
		time.sleep(time.Millisecond)
	}
	return tool_error(.Internal, "cancellation was not observed", ctx.allocator)
}

@(private)
_cancel_worker :: proc(args: ^_Cancel_Worker) {
	args.response, args.status = dispatch(args.server, transmute([]u8)args.request, &args.ctx)
}

@(test)
execution_host_thread_cancels_active_handler :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	state: _Cancel_State
	observer := Observer{
		user_data = &state,
		on_tool_end = _cancel_observer_tool_end,
		on_error = _cancel_observer_error,
	}
	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "cancel", version = "1", observer = &observer}, mem.tracking_allocator(&track)), Init_Error.None)
	defer destroy(&s)
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "work", input_schema = `{"type":"object"}`},
		request_handler = _cancel_handler,
		user_data = &state,
	}), Registration_Error.None)

	token: Cancellation_Token
	cancellation_token_init(&token)
	args := _Cancel_Worker{
		server = &s,
		token = &token,
		state = &state,
		request = `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"work","arguments":{}}}`,
	}
	testing.expect_value(t, runtime.arena_init(&args.arena, 64 * 1024, mem.tracking_allocator(&track)), nil)
	args.ctx = Request_Context{allocator = runtime.arena_allocator(&args.arena), cancellation = &token}
	worker := thread.create_and_start_with_poly_data(&args, _cancel_worker)
	if worker == nil {
		runtime.arena_destroy(&args.arena)
		testing.expect(t, false, "host worker thread could not be created")
		return
	}

	started_at := time.now()
	for !sync.atomic_load(&state.started) && time.diff(started_at, time.now()) < 2 * time.Second {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&state.started), "handler did not start")
	cancellation_token_cancel(&token)
	thread.join(worker)
	thread.destroy(worker)

	testing.expect(t, sync.atomic_load(&state.observed), "handler did not observe cooperative cancellation")
	testing.expect_value(t, state.calls, 1)
	testing.expect_value(t, args.status, Dispatch_Status.Ok)
	_expect_fragments(t, args.response, []string{`"isError":true`, `"kind":"cancelled"`})
	testing.expect_value(t, sync.atomic_load(&state.tool_ends), 1)
	testing.expect_value(t, sync.atomic_load(&state.errors), 1)
	runtime.arena_destroy(&args.arena)
	destroy(&s)
	testing.expect_value(t, track.current_memory_allocated, i64(0))
}
