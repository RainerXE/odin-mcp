package mcp

import "base:runtime"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

_CONCURRENT_WORKERS :: 4

@(private)
_Concurrent_State :: struct {
	arrived: int,
	release: bool,
}

@(private)
_Concurrent_Args :: struct {
	server:   ^Server,
	state:    ^_Concurrent_State,
	request:  string,
	arena:    runtime.Arena,
	ctx:      Request_Context,
	response: string,
	status:   Dispatch_Status,
}

@(private)
_concurrent_handler :: proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result {
	state := cast(^_Concurrent_State)ctx.tool_user_data
	sync.atomic_add(&state.arrived, 1)
	for !sync.atomic_load(&state.release) {
		time.sleep(time.Millisecond)
	}
	return tool_ok("concurrent", ctx.allocator)
}

@(private)
_concurrent_worker :: proc(args: ^_Concurrent_Args) {
	args.response, args.status = dispatch(args.server, transmute([]u8)args.request, &args.ctx)
}

@(test)
execution_concurrent_dispatch_uses_host_workers_and_request_arenas :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "concurrent", version = "1"}, mem.tracking_allocator(&track)), Init_Error.None)
	defer destroy(&s)
	state: _Concurrent_State
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "work", input_schema = `{"type":"object"}`},
		request_handler = _concurrent_handler,
		user_data = &state,
	}), Registration_Error.None)

	requests := [_CONCURRENT_WORKERS]string{
		`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"work","arguments":{}}}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"work","arguments":{}}}`,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"work","arguments":{}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"work","arguments":{}}}`,
	}
	expected_ids := [_CONCURRENT_WORKERS]string{`"id":1`, `"id":2`, `"id":3`, `"id":4`}
	args := make([]_Concurrent_Args, _CONCURRENT_WORKERS, context.allocator)
	defer delete(args)
	threads := make([]^thread.Thread, _CONCURRENT_WORKERS, context.allocator)
	defer delete(threads)

	for i in 0 ..< _CONCURRENT_WORKERS {
		args[i].server = &s
		args[i].state = &state
		args[i].request = requests[i]
		testing.expect_value(t, runtime.arena_init(&args[i].arena, 64 * 1024, mem.tracking_allocator(&track)), nil)
		args[i].ctx = Request_Context{allocator = runtime.arena_allocator(&args[i].arena)}
	}

	created := 0
	for i in 0 ..< _CONCURRENT_WORKERS {
		threads[i] = thread.create_and_start_with_poly_data(&args[i], _concurrent_worker)
		if threads[i] != nil { created += 1 }
	}

	started_at := time.now()
	for created == _CONCURRENT_WORKERS && sync.atomic_load(&state.arrived) < _CONCURRENT_WORKERS && time.diff(started_at, time.now()) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
	arrived_before_release := sync.atomic_load(&state.arrived)
	sync.atomic_store(&state.release, true)
	for i in 0 ..< _CONCURRENT_WORKERS {
		if threads[i] != nil {
			thread.join(threads[i])
			thread.destroy(threads[i])
		}
	}

	testing.expect_value(t, created, _CONCURRENT_WORKERS)
	testing.expect_value(t, arrived_before_release, _CONCURRENT_WORKERS)
	for i in 0 ..< _CONCURRENT_WORKERS {
		testing.expect_value(t, args[i].status, Dispatch_Status.Ok)
		testing.expect(t, strings.contains(args[i].response, expected_ids[i]), args[i].response)
		testing.expect(t, strings.contains(args[i].response, "concurrent"), args[i].response)
		runtime.arena_destroy(&args[i].arena)
	}
	destroy(&s)
	testing.expect_value(t, track.current_memory_allocated, i64(0))
}
