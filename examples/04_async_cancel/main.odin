package main

import "base:runtime"
import "core:encoding/json"
import "core:sync"
import "core:thread"
import "core:time"
import mcp "../../mcp"

_Worker_Args :: struct {
	app:   rawptr,
	raw:   []u8,
	arena: runtime.Arena,
}

_App :: struct {
	server:    mcp.Server,
	token:     mcp.Cancellation_Token,
	active:    bool,
	active_id: mcp.Request_ID,
	worker:    ^thread.Thread,
	args:      ^_Worker_Args,
	output_mutex: sync.Mutex,
}

_write_output :: proc(app: ^_App, message: string) {
	sync.mutex_lock(&app.output_mutex)
	defer sync.mutex_unlock(&app.output_mutex)
	mcp.write_string_message(message)
}

_worker_progress :: proc(user_data: rawptr, token: string, current: i64, total: i64, message: string) {
	app := cast(^_App)user_data
	notification := mcp.build_progress_notification(token, current, total, message, context.temp_allocator)
	_write_output(app, notification)
}

_work_handler :: proc(ctx: ^mcp.Request_Context, params: json.Value) -> mcp.Tool_Result {
	mcp.report_progress(ctx, 0, 1, "started")
	for _ in 0 ..< 2000 {
		if mcp.request_cancellation_requested(ctx) {
			mcp.report_progress(ctx, 1, 1, "cancelled")
			return mcp.tool_ok("handler finished", ctx.allocator)
		}
		time.sleep(time.Millisecond)
	}
	return mcp.tool_error(.Internal, "cancellation was not observed", ctx.allocator)
}

_worker :: proc(args: ^_Worker_Args) {
	app := cast(^_App)args.app
	if runtime.arena_init(&args.arena, 64 * 1024, context.allocator) != nil {
		delete(args.raw)
		return
	}
	ctx := mcp.Request_Context{
		allocator = runtime.arena_allocator(&args.arena),
		cancellation = &app.token,
		progress = _worker_progress,
		progress_user_data = app,
	}
	response, status := mcp.dispatch(&app.server, args.raw, &ctx)
	if status == .Ok && mcp.request_cancellation_status(&ctx) != .Cancelled {
		_write_output(app, response)
	}
	runtime.arena_destroy(&args.arena)
	delete(args.raw)
}

_on_message :: proc(user_data: rawptr, message: mcp.Stdio_Message) {
	app := cast(^_App)user_data
	switch message.kind {
	case .Cancellation:
		if app.active && message.has_cancellation_id && mcp.request_id_equal(message.cancellation_id, app.active_id) {
			mcp.cancellation_token_cancel(&app.token)
		}
	case .Too_Large:
		response := mcp.build_error_response({}, mcp.ERR_INVALID_REQUEST, "message exceeds maximum size", context.temp_allocator)
		_write_output(app, response)
	case .Invalid:
		ctx := mcp.Request_Context{allocator = context.temp_allocator}
		response, status := mcp.dispatch(&app.server, message.raw, &ctx)
		if status == .Ok { _write_output(app, response) }
	case .Request:
		// This example intentionally permits one in-flight numeric request.
		_, integer_id := message.id.(i64)
		_, float_id := message.id.(f64)
		if !integer_id && !float_id {
			response := mcp.build_error_response(message.id, mcp.ERR_INVALID_PARAMS, "example requires a numeric request id", context.temp_allocator)
			_write_output(app, response)
			return
		}
		if app.active { return }
		app.active = true
		app.active_id = message.id
		raw := make([]u8, len(message.raw), context.allocator)
		copy(raw, message.raw)
		args := new(_Worker_Args, context.allocator)
		args.app = app
		args.raw = raw
		app.args = args
		app.worker = thread.create_and_start_with_poly_data(args, _worker)
		if app.worker == nil {
			app.active = false
			app.args = nil
			delete(raw)
			free(args)
		}
	case .Notification:
		// Other notifications need no response in this example.
	}
}

main :: proc() {
	app: _App
	if mcp.init(&app.server, mcp.Server_Config{name = "async-cancel-example", version = "1.0.0"}, context.allocator) != .None {
		panic("mcp.init failed")
	}
	defer mcp.destroy(&app.server)
	mcp.cancellation_token_init(&app.token)
	if mcp.register_tool(&app.server, mcp.Tool{
		defn = mcp.ToolDefinition{name = "work", input_schema = `{"type":"object"}`},
		request_handler = _work_handler,
	}) != .None {
		panic("mcp.register_tool failed")
	}

	mcp.serve_stdio_with_callback(&app.server, _on_message, &app)
	if app.worker != nil {
		thread.join(app.worker)
		thread.destroy(app.worker)
	}
	if app.args != nil { free(app.args) }
}
