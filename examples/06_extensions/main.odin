package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import mcp "../../mcp"

_Example_Tasks :: struct {
	arena: runtime.Arena,
	task:  mcp.Task,
	used:  bool,
}

_clone_task :: proc(state: ^_Example_Tasks, task: mcp.Task) -> mcp.Task {
	out := task
	allocator := runtime.arena_allocator(&state.arena)
	out.task_id = strings.clone(task.task_id, allocator)
	out.status_message = strings.clone(task.status_message, allocator)
	out.created_at = strings.clone(task.created_at, allocator)
	out.last_updated_at = strings.clone(task.last_updated_at, allocator)
	out.input_requests = strings.clone(task.input_requests, allocator)
	out.result_json = strings.clone(task.result_json, allocator)
	out.error_json = strings.clone(task.error_json, allocator)
	out.meta = strings.clone(task.meta, allocator)
	return out
}

_task_create :: proc(user_data: rawptr, task: mcp.Task, ctx: ^mcp.Request_Context) -> mcp.Task_Store_Result {
	state := cast(^_Example_Tasks)user_data
	if state.used { return mcp.Task_Store_Result{status = .Error, message = "example holds one task"} }
	state.task = _clone_task(state, task)
	state.used = true
	return mcp.Task_Store_Result{status = .Ok}
}

_task_get :: proc(user_data: rawptr, task_id: string, ctx: ^mcp.Request_Context) -> (mcp.Task, mcp.Task_Store_Result) {
	state := cast(^_Example_Tasks)user_data
	if !state.used || state.task.task_id != task_id {
		return mcp.Task{}, mcp.Task_Store_Result{status = .Not_Found}
	}
	return state.task, mcp.Task_Store_Result{status = .Ok}
}

_task_update :: proc(user_data: rawptr, task_id: string, input_responses: json.Value, ctx: ^mcp.Request_Context) -> mcp.Task_Store_Result {
	state := cast(^_Example_Tasks)user_data
	if !state.used || state.task.task_id != task_id {
		return mcp.Task_Store_Result{status = .Not_Found}
	}
	state.task.status = .Completed
	state.task.result_json = strings.clone(`{"content":[{"type":"text","text":"updated"}],"isError":false}`, runtime.arena_allocator(&state.arena))
	return mcp.Task_Store_Result{status = .Ok}
}

_task_cancel :: proc(user_data: rawptr, task_id: string, ctx: ^mcp.Request_Context) -> mcp.Task_Store_Result {
	state := cast(^_Example_Tasks)user_data
	if !state.used || state.task.task_id != task_id {
		return mcp.Task_Store_Result{status = .Not_Found}
	}
	state.task.status = .Cancelled
	return mcp.Task_Store_Result{status = .Ok}
}

_Example_Subscriptions :: struct {
	active: bool,
	id:     i64,
}

_subscription_listen :: proc(user_data: rawptr, subscription_id: mcp.Request_ID, requested: mcp.Subscription_Filter, ctx: ^mcp.Request_Context) -> mcp.Subscription_Listen_Result {
	state := cast(^_Example_Subscriptions)user_data
	id, ok := subscription_id.(i64)
	if !ok { return mcp.Subscription_Listen_Result{error_message = "example requires a numeric subscription id"} }
	state.active = true
	state.id = id
	return mcp.Subscription_Listen_Result{acknowledged = requested}
}

_subscription_cancel :: proc(user_data: rawptr, subscription_id: mcp.Request_ID, ctx: ^mcp.Request_Context) {
	state := cast(^_Example_Subscriptions)user_data
	if state.active && mcp.request_id_equal(subscription_id, state.id) { state.active = false }
}

_confirm_handler :: proc(ctx: ^mcp.Request_Context, params: json.Value) -> mcp.Tool_Result {
	if ctx.input_responses != nil {
		if ctx.request_state != "example-state" {
			return mcp.tool_error(.Invalid_Params, "unexpected requestState", ctx.allocator)
		}
		_, ok := mcp.request_input_response(ctx, "confirm")
		if !ok { return mcp.tool_error(.Invalid_Params, "missing confirmation", ctx.allocator) }
		return mcp.tool_ok("confirmed", ctx.allocator)
	}
	result, ok := mcp.tool_input_required(`{"confirm":{"method":"elicitation/create","params":{"mode":"form","message":"Continue?","requestedSchema":{"type":"object"}}}}`, "example-state", ctx.allocator)
	if !ok { return mcp.tool_error(.Internal, "could not create input request", ctx.allocator) }
	return result
}

_work_handler :: proc(ctx: ^mcp.Request_Context, params: json.Value) -> mcp.Tool_Result {
	result, ok := mcp.tool_task(mcp.Task{
		task_id = "example-task",
		status = .Working,
		created_at = "2026-12-25T12:00:00Z",
		last_updated_at = "2026-12-25T12:00:00Z",
		ttl_ms = mcp.Optional_Int{set = true, value = 60000},
	}, ctx.allocator)
	if !ok { return mcp.tool_error(.Internal, "could not create task", ctx.allocator) }
	return result
}

_emit_handler :: proc(ctx: ^mcp.Request_Context, params: json.Value) -> mcp.Tool_Result {
	state := cast(^_Example_Subscriptions)ctx.tool_user_data
	if !state.active { return mcp.tool_error(.Conflict, "no active subscription", ctx.allocator) }
	event, ok := mcp.build_subscription_notification(state.id, "notifications/tools/list_changed", "", ctx.allocator)
	if !ok { return mcp.tool_error(.Internal, "could not build subscription event", ctx.allocator) }
	// Synchronous stdio calls this handler on its only output thread.
	fmt.println(event)
	return mcp.tool_ok("emitted", ctx.allocator)
}

_expect_exchange :: proc(server: ^mcp.Server, payload: string, expected: mcp.Dispatch_Status) {
	arena: runtime.Arena
	if runtime.arena_init(&arena, 64 * 1024, context.allocator) != nil { panic("request arena init failed") }
	defer runtime.arena_destroy(&arena)
	ctx := mcp.Request_Context{allocator = runtime.arena_allocator(&arena)}
	response, status := mcp.dispatch(server, transmute([]u8)payload, &ctx)
	if status != expected { panic("unexpected dispatch status") }
	if response != "" { fmt.println(response) }
}

main :: proc() {
	tasks: _Example_Tasks
	if runtime.arena_init(&tasks.arena, 64 * 1024, context.allocator) != nil { panic("task arena init failed") }
	defer runtime.arena_destroy(&tasks.arena)
	task_store := mcp.Task_Store{
		user_data = &tasks,
		create = _task_create,
		get = _task_get,
		update = _task_update,
		cancel = _task_cancel,
	}
	subscriptions: _Example_Subscriptions
	subscription_handler := mcp.Subscription_Handler{
		user_data = &subscriptions,
		capabilities = mcp.Subscription_Capabilities{tools_list_changed = true},
		listen = _subscription_listen,
		cancel = _subscription_cancel,
	}

	server: mcp.Server
	if mcp.init(&server, mcp.Server_Config{
		name = "odin-mcp-extensions",
		version = "1.0.0",
		task_store = &task_store,
		subscriptions = &subscription_handler,
	}, context.allocator) != .None { panic("mcp.init failed") }
	defer mcp.destroy(&server)
	if mcp.register_tool(&server, mcp.Tool{
		defn = mcp.ToolDefinition{name = "confirm", input_schema = `{"type":"object"}`},
		request_handler = _confirm_handler,
	}) != .None { panic("register confirm failed") }
	if mcp.register_tool(&server, mcp.Tool{
		defn = mcp.ToolDefinition{name = "work", input_schema = `{"type":"object"}`},
		request_handler = _work_handler,
	}) != .None { panic("register work failed") }
	if mcp.register_tool(&server, mcp.Tool{
		defn = mcp.ToolDefinition{name = "emit", input_schema = `{"type":"object"}`},
		request_handler = _emit_handler,
		user_data = &subscriptions,
	}) != .None { panic("register emit failed") }

	if len(os.args) > 1 && os.args[1] == "stdio" {
		mcp.serve_stdio(&server)
		return
	}

	capabilities :: `{"elicitation":{},"extensions":{"io.modelcontextprotocol/tasks":{}}}`
	meta :: `"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":` + capabilities + `}`
	_expect_exchange(&server, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{` + meta + `,"name":"confirm","arguments":{}}}`, .Ok)
	_expect_exchange(&server, `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{` + meta + `,"name":"confirm","arguments":{},"inputResponses":{"confirm":{"action":"accept","content":{}}},"requestState":"example-state"}}`, .Ok)
	_expect_exchange(&server, `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{` + meta + `,"name":"work","arguments":{}}}`, .Ok)

	// The host executes work and changes its own stored task between requests.
	tasks.task.status = .Completed
	tasks.task.result_json = strings.clone(`{"content":[{"type":"text","text":"finished"}],"isError":false}`, runtime.arena_allocator(&tasks.arena))
	_expect_exchange(&server, `{"jsonrpc":"2.0","id":4,"method":"tasks/get","params":{` + meta + `,"taskId":"example-task"}}`, .Ok)

	_expect_exchange(&server, `{"jsonrpc":"2.0","id":7,"method":"subscriptions/listen","params":{` + meta + `,"notifications":{"toolsListChanged":true}}}`, .Subscription)
	event, ok := mcp.build_subscription_notification(i64(7), "notifications/tools/list_changed", "", context.temp_allocator)
	if !ok { panic("could not build subscription event") }
	fmt.println(event)
	_expect_exchange(&server, `{"jsonrpc":"2.0","method":"notifications/cancelled","params":{` + meta + `,"requestId":7}}`, .Notification)
}
