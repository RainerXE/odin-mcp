package mcp

import "base:runtime"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"

@(private)
_TASKS_CLIENT_CAPABILITIES :: `{"elicitation":{},"extensions":{"io.modelcontextprotocol/tasks":{}}}`
@(private)
_TASKS_ONLY_CAPABILITIES :: `{"extensions":{"io.modelcontextprotocol/tasks":{}}}`

@(private)
_Fake_Task_Store :: struct {
	arena:        runtime.Arena,
	store:        Task_Store,
	tasks:        [8]Task,
	used:         [8]bool,
	creates:      int,
	updates:      int,
	cancels:      int,
	saw_update:      bool,
	fail_create:     bool,
	get_override:    Task,
	has_get_override: bool,
}

@(private)
_fake_task_allocator :: proc(fake: ^_Fake_Task_Store) -> runtime.Allocator {
	return runtime.arena_allocator(&fake.arena)
}

@(private)
_clone_fake_task :: proc(fake: ^_Fake_Task_Store, task: Task) -> Task {
	out := task
	allocator := _fake_task_allocator(fake)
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

@(private)
_fake_task_index :: proc(fake: ^_Fake_Task_Store, task_id: string) -> int {
	for i in 0 ..< len(fake.tasks) {
		if fake.used[i] && fake.tasks[i].task_id == task_id { return i }
	}
	return -1
}

@(private)
_fake_task_create :: proc(user_data: rawptr, task: Task, ctx: ^Request_Context) -> Task_Store_Result {
	fake := cast(^_Fake_Task_Store)user_data
	if fake.fail_create { return Task_Store_Result{status = .Error, message = "create failed"} }
	if _fake_task_index(fake, task.task_id) >= 0 {
		return Task_Store_Result{status = .Error, message = "duplicate task"}
	}
	for i in 0 ..< len(fake.tasks) {
		if fake.used[i] { continue }
		fake.tasks[i] = _clone_fake_task(fake, task)
		fake.used[i] = true
		fake.creates += 1
		return Task_Store_Result{status = .Ok}
	}
	return Task_Store_Result{status = .Error, message = "task store full"}
}

@(private)
_fake_task_get :: proc(user_data: rawptr, task_id: string, ctx: ^Request_Context) -> (Task, Task_Store_Result) {
	fake := cast(^_Fake_Task_Store)user_data
	if fake.has_get_override { return fake.get_override, Task_Store_Result{status = .Ok} }
	index := _fake_task_index(fake, task_id)
	if index < 0 { return Task{}, Task_Store_Result{status = .Not_Found} }
	return fake.tasks[index], Task_Store_Result{status = .Ok}
}

@(private)
_fake_task_update :: proc(user_data: rawptr, task_id: string, input_responses: json.Value, ctx: ^Request_Context) -> Task_Store_Result {
	fake := cast(^_Fake_Task_Store)user_data
	fake.updates += 1
	responses, ok := input_responses.(json.Object)
	response, response_ok := responses["confirm"].(json.Object)
	content, content_ok := response["content"].(json.Object)
	count, count_ok := content["count"].(json.Integer)
	fake.saw_update = ok && response_ok && content_ok && count_ok && i64(count) == 9

	index := _fake_task_index(fake, task_id)
	if index < 0 { return Task_Store_Result{status = .Not_Found} }
	fake.tasks[index].status = .Completed
	fake.tasks[index].result_json = strings.clone(`{"content":[{"type":"text","text":"finished"}],"isError":false}`, _fake_task_allocator(fake))
	fake.tasks[index].last_updated_at = strings.clone("2026-12-25T12:00:00Z", _fake_task_allocator(fake))
	return Task_Store_Result{status = .Ok}
}

@(private)
_fake_task_cancel :: proc(user_data: rawptr, task_id: string, ctx: ^Request_Context) -> Task_Store_Result {
	fake := cast(^_Fake_Task_Store)user_data
	index := _fake_task_index(fake, task_id)
	if index < 0 { return Task_Store_Result{status = .Not_Found} }
	fake.cancels += 1
	fake.tasks[index].status = .Cancelled
	fake.tasks[index].last_updated_at = strings.clone("2026-12-25T12:01:00Z", _fake_task_allocator(fake))
	return Task_Store_Result{status = .Ok}
}

@(private)
_fake_task_store_init :: proc(fake: ^_Fake_Task_Store, allocator: runtime.Allocator) {
	fake^ = {}
	if runtime.arena_init(&fake.arena, 64 * 1024, allocator) != nil { panic("fake task arena init failed") }
	fake.store = Task_Store{
		user_data = fake,
		create = _fake_task_create,
		get = _fake_task_get,
		update = _fake_task_update,
		cancel = _fake_task_cancel,
	}
}

@(private)
_task_tool_handler :: proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result {
	task_id := "task-default"
	if obj, ok := params.(json.Object); ok {
		if value, ok := obj["id"].(json.String); ok { task_id = string(value) }
	}
	result, ok := tool_task(Task{
		task_id = task_id,
		status = .Working,
		status_message = "running",
		created_at = "2026-12-25T11:00:00Z",
		last_updated_at = "2026-12-25T11:00:00Z",
		ttl_ms = Optional_Int{set = true, value = 60000},
		poll_interval_ms = Optional_Int{set = true, value = 5000},
	}, ctx.allocator)
	if !ok { return tool_error(.Internal, "invalid task", ctx.allocator) }
	return result
}

@(private)
_invalid_task_handler :: proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result {
	return Tool_Result{kind = .Task, task = Task{
		task_id = "invalid-completed",
		status = .Completed,
		created_at = "2026-12-25T11:00:00Z",
		last_updated_at = "2026-12-25T11:00:00Z",
	}}
}

@(private)
_input_task_handler :: proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result {
	return Tool_Result{kind = .Task, task = Task{
		task_id = "input-task",
		status = .Input_Required,
		created_at = "2026-12-25T11:00:00Z",
		last_updated_at = "2026-12-25T11:00:00Z",
		input_requests = `{"confirm":{"method":"elicitation/create","params":{"mode":"form","message":"Continue?","requestedSchema":{"type":"object"}}}}`,
	}}
}

@(private)
_invalid_input_task_handler :: proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result {
	return Tool_Result{kind = .Task, task = Task{
		task_id = "invalid-input-task",
		status = .Input_Required,
		created_at = "2026-12-25T11:00:00Z",
		last_updated_at = "2026-12-25T11:00:00Z",
		input_requests = `{"x":{"method":"unknown"}}`,
	}}
}

@(private)
_task_call :: proc(id: string, task_id: string, capabilities: string = _TASKS_CLIENT_CAPABILITIES) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `,"name":"work","arguments":{"id":"`)
	strings.write_string(&b, task_id)
	strings.write_string(&b, `"}`)
	return _extension_payload(id, "tools/call", capabilities, strings.to_string(b))
}

@(private)
_task_method_payload :: proc(id: string, method: string, task_id: string, capabilities: string = _TASKS_CLIENT_CAPABILITIES, extra: string = "") -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `,"taskId":"`)
	strings.write_string(&b, task_id)
	strings.write_string(&b, `"`)
	strings.write_string(&b, extra)
	return _extension_payload(id, method, capabilities, strings.to_string(b))
}

@(test)
tasks_host_store_creation_polling_update_cancel_and_memory :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	_, constructor_ok := tool_task(Task{
		task_id = "invalid-constructor",
		status = .Completed,
		created_at = "2026-12-25T11:00:00Z",
		last_updated_at = "2026-12-25T11:00:00Z",
	}, context.temp_allocator)
	testing.expect(t, !constructor_ok, "completed tasks need a result before creation")
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	fake: _Fake_Task_Store
	_fake_task_store_init(&fake, mem.tracking_allocator(&track))
	s: Server
	testing.expect_value(t, init(&s, Server_Config{
		name = "tasks",
		version = "1",
		task_store = &fake.store,
	}, mem.tracking_allocator(&track)), Init_Error.None)
	defer destroy(&s)
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "work", input_schema = `{"type":"object"}`},
		request_handler = _task_tool_handler,
	}), Registration_Error.None)
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "invalid", input_schema = `{"type":"object"}`},
		request_handler = _invalid_task_handler,
	}), Registration_Error.None)

	discover := _extension_payload("0", "server/discover", `{}`)
	discover_response, _ := _extension_dispatch(&s, discover)
	_expect_fragments(t, discover_response, []string{`"extensions":{"io.modelcontextprotocol/tasks":{}}`})
	legacy_initialize := `{"jsonrpc":"2.0","id":90,"method":"initialize","params":{}}`
	legacy_response, _ := _extension_dispatch(&s, legacy_initialize)
	testing.expect(t, !strings.contains(legacy_response, `"extensions"`))

	missing := _task_call("1", "task-missing-cap", `{}`)
	missing_response, _ := _extension_dispatch(&s, missing)
	testing.expect(t, strings.contains(missing_response, `"code":-32021`), missing)
	_expect_fragments(t, missing_response, []string{`"requiredCapabilities":{"extensions":{"io.modelcontextprotocol/tasks":{}}}`})
	testing.expect_value(t, fake.creates, 0)

	created := _task_call("2", "task-working")
	created_response, _ := _extension_dispatch(&s, created)
	testing.expect(t, strings.contains(created_response, `"resultType":"task"`), created)
	_expect_fragments(t, created_response, []string{
		`"resultType":"task"`,
		`"taskId":"task-working"`,
		`"status":"working"`,
		`"ttlMs":60000`,
		`"pollIntervalMs":5000`,
	})
	testing.expect_value(t, fake.creates, 1)

	get_missing_cap := _task_method_payload("3", "tasks/get", "task-working", `{}`)
	get_missing_response, _ := _extension_dispatch(&s, get_missing_cap)
	testing.expect(t, strings.contains(get_missing_response, `"code":-32021`))

	unknown := _task_method_payload("4", "tasks/get", "unknown")
	unknown_response, _ := _extension_dispatch(&s, unknown)
	testing.expect(t, strings.contains(unknown_response, `"code":-32602`))

	working := _task_method_payload("5", "tasks/get", "task-working")
	working_response, _ := _extension_dispatch(&s, working)
	_expect_fragments(t, working_response, []string{`"resultType":"complete"`, `"taskId":"task-working"`, `"status":"working"`})

	input_index := _fake_task_index(&fake, "task-working")
	fake.tasks[input_index].status = .Input_Required
	fake.tasks[input_index].input_requests = strings.clone(`{"confirm":{"method":"elicitation/create","params":{"mode":"form","message":"Continue?","requestedSchema":{"type":"object"}}}}`, _fake_task_allocator(&fake))
	input_get := _task_method_payload("6", "tasks/get", "task-working")
	input_response, _ := _extension_dispatch(&s, input_get)
	_expect_fragments(t, input_response, []string{`"status":"input_required"`, `"inputRequests":`, `"method":"elicitation/create"`})

	input_missing_cap := _task_method_payload("7", "tasks/get", "task-working", _TASKS_ONLY_CAPABILITIES)
	input_missing_response, _ := _extension_dispatch(&s, input_missing_cap)
	_expect_fragments(t, input_missing_response, []string{`"code":-32021`, `"requiredCapabilities":{"elicitation":{}}`})

	update_missing := _task_method_payload("8", "tasks/update", "task-working", _TASKS_CLIENT_CAPABILITIES)
	update_missing_response, _ := _extension_dispatch(&s, update_missing)
	testing.expect(t, strings.contains(update_missing_response, `"message":"missing 'inputResponses' in params"`))

	update := _task_method_payload("9", "tasks/update", "task-working", _TASKS_CLIENT_CAPABILITIES, `,"inputResponses":{"confirm":{"action":"accept","content":{"count":9}}}`)
	update_response, _ := _extension_dispatch(&s, update)
	_expect_fragments(t, update_response, []string{`"resultType":"complete"`})
	testing.expect_value(t, fake.updates, 1)
	testing.expect(t, fake.saw_update)

	completed := _task_method_payload("10", "tasks/get", "task-working")
	completed_response, _ := _extension_dispatch(&s, completed)
	_expect_fragments(t, completed_response, []string{`"status":"completed"`, `"result":`, `"text":"finished"`})

	fake.has_get_override = true
	fake.get_override = Task{
		task_id = "different-task",
		status = .Working,
		created_at = "2026-12-25T11:00:00Z",
		last_updated_at = "2026-12-25T11:00:00Z",
	}
	mismatch := _task_method_payload("19", "tasks/get", "task-working")
	mismatch_response, _ := _extension_dispatch(&s, mismatch)
	_expect_fragments(t, mismatch_response, []string{`"code":-32603`, `"host returned an invalid task"`})
	fake.get_override.task_id = "task-working"
	fake.get_override.status = .Completed
	invalid_get := _task_method_payload("20", "tasks/get", "task-working")
	invalid_get_response, _ := _extension_dispatch(&s, invalid_get)
	_expect_fragments(t, invalid_get_response, []string{`"code":-32603`, `"host returned an invalid task"`})
	fake.has_get_override = false

	_, _ = _extension_dispatch(&s, _task_call("11", "task-cancel"))
	cancel := _task_method_payload("12", "tasks/cancel", "task-cancel")
	cancel_response, _ := _extension_dispatch(&s, cancel)
	testing.expect(t, strings.contains(cancel_response, `"resultType":"complete"`))
	testing.expect_value(t, fake.cancels, 1)
	cancelled := _task_method_payload("13", "tasks/get", "task-cancel")
	cancelled_response, _ := _extension_dispatch(&s, cancelled)
	testing.expect(t, strings.contains(cancelled_response, `"status":"cancelled"`))

	_, _ = _extension_dispatch(&s, _task_call("14", "task-failed"))
	failed_index := _fake_task_index(&fake, "task-failed")
	fake.tasks[failed_index].status = .Failed
	fake.tasks[failed_index].status_message = "boom"
	fake.tasks[failed_index].error_json = strings.clone(`{"code":-32603,"message":"boom"}`, _fake_task_allocator(&fake))
	failed := _task_method_payload("15", "tasks/get", "task-failed")
	failed_response, _ := _extension_dispatch(&s, failed)
	_expect_fragments(t, failed_response, []string{`"status":"failed"`, `"statusMessage":"boom"`, `"error":`, `"code":-32603`, `"message":"boom"`})

	fake.fail_create = true
	create_error := _task_call("16", "task-create-error")
	create_error_response, _ := _extension_dispatch(&s, create_error)
	_expect_fragments(t, create_error_response, []string{`"code":-32603`, `"create failed"`})
	fake.fail_create = false

	invalid := _extension_payload("17", "tools/call", _TASKS_CLIENT_CAPABILITIES, `,"name":"invalid","arguments":{}`)
	invalid_response, _ := _extension_dispatch(&s, invalid)
	testing.expect(t, strings.contains(invalid_response, `"invalid task result"`))
	testing.expect_value(t, fake.creates, 3)

	legacy_task := `{"jsonrpc":"2.0","id":18,"method":"tasks/get","params":{"taskId":"task-working"}}`
	legacy_task_response, _ := _extension_dispatch(&s, legacy_task)
	testing.expect(t, strings.contains(legacy_task_response, `"code":-32601`))

	destroy(&s)
	runtime.arena_destroy(&fake.arena)
	testing.expect_value(t, track.current_memory_allocated, i64(0))
}

@(test)
tasks_create_validates_input_requests_before_persistence :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	fake: _Fake_Task_Store
	_fake_task_store_init(&fake, context.allocator)
	defer runtime.arena_destroy(&fake.arena)
	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "task-input-validation", version = "1", task_store = &fake.store}, context.allocator), Init_Error.None)
	defer destroy(&s)
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "input", input_schema = `{"type":"object"}`},
		request_handler = _input_task_handler,
	}), Registration_Error.None)
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "invalid-input", input_schema = `{"type":"object"}`},
		request_handler = _invalid_input_task_handler,
	}), Registration_Error.None)

	invalid := _extension_payload("1", "tools/call", _TASKS_CLIENT_CAPABILITIES, `,"name":"invalid-input","arguments":{}`)
	invalid_response, _ := _extension_dispatch(&s, invalid)
	_expect_fragments(t, invalid_response, []string{`"code":-32603`, `"unsupported input request method"`})
	testing.expect_value(t, fake.creates, 0)

	missing_capability := _extension_payload("2", "tools/call", _TASKS_ONLY_CAPABILITIES, `,"name":"input","arguments":{}`)
	missing_response, _ := _extension_dispatch(&s, missing_capability)
	_expect_fragments(t, missing_response, []string{`"code":-32021`, `"requiredCapabilities":{"elicitation":{}}`})
	testing.expect_value(t, fake.creates, 0)

	created := _extension_payload("3", "tools/call", _TASKS_CLIENT_CAPABILITIES, `,"name":"input","arguments":{}`)
	created_response, _ := _extension_dispatch(&s, created)
	_expect_fragments(t, created_response, []string{`"resultType":"task"`, `"status":"input_required"`})
	testing.expect(t, !strings.contains(created_response, `"inputRequests"`))
	testing.expect_value(t, fake.creates, 1)

	poll_missing := _task_method_payload("4", "tasks/get", "input-task", _TASKS_ONLY_CAPABILITIES)
	poll_missing_response, _ := _extension_dispatch(&s, poll_missing)
	testing.expect(t, strings.contains(poll_missing_response, `"code":-32021`))
	polled := _task_method_payload("5", "tasks/get", "input-task", _TASKS_CLIENT_CAPABILITIES)
	polled_response, _ := _extension_dispatch(&s, polled)
	_expect_fragments(t, polled_response, []string{`"status":"input_required"`, `"inputRequests":`, `"method":"elicitation/create"`})
}

@(test)
tasks_require_a_complete_host_store :: proc(t: ^testing.T) {
	store := Task_Store{}
	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "bad", version = "1", task_store = &store}, context.allocator), Init_Error.Invalid_Config)

	plain: Server
	testing.expect_value(t, init(&plain, Server_Config{name = "plain", version = "1"}, context.allocator), Init_Error.None)
	defer destroy(&plain)
	request := _extension_payload("1", "tasks/get", _TASKS_CLIENT_CAPABILITIES, `,"taskId":"missing"`)
	response, _ := _extension_dispatch(&plain, request)
	testing.expect(t, strings.contains(response, `"code":-32601`))
}
