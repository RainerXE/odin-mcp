package mcp

import "base:runtime"
import "core:strings"
import "core:testing"

@(private)
_Fake_Subscriptions :: struct {
	handler:          Subscription_Handler,
	listen_calls:     int,
	cancel_calls:     int,
	saw_tools:        bool,
	saw_resources:    bool,
	saw_resource_count: int,
	saw_task_count:   int,
	cancel_string_ok: bool,
	fail_listen:      bool,
}

@(private)
_fake_subscription_listen :: proc(user_data: rawptr, subscription_id: Request_ID, requested: Subscription_Filter, ctx: ^Request_Context) -> Subscription_Listen_Result {
	state := cast(^_Fake_Subscriptions)user_data
	state.listen_calls += 1
	state.saw_tools = requested.tools_list_changed
	state.saw_resources = requested.resources_list_changed
	state.saw_resource_count = len(requested.resource_subscriptions)
	state.saw_task_count = len(requested.task_ids)
	if state.fail_listen { return Subscription_Listen_Result{error_message = "listen failed"} }

	acknowledged := requested
	acknowledged.prompts_list_changed = true
	if len(requested.resource_subscriptions) > 0 {
		uris := make([]string, len(requested.resource_subscriptions) + 2, ctx.allocator)
		copy(uris, requested.resource_subscriptions)
		uris[len(requested.resource_subscriptions)] = requested.resource_subscriptions[0]
		uris[len(requested.resource_subscriptions) + 1] = "test://extra"
		acknowledged.resource_subscriptions = uris
	}
	return Subscription_Listen_Result{acknowledged = acknowledged}
}

@(private)
_fake_subscription_cancel :: proc(user_data: rawptr, subscription_id: Request_ID, ctx: ^Request_Context) {
	state := cast(^_Fake_Subscriptions)user_data
	state.cancel_calls += 1
	state.cancel_string_ok = request_id_equal(subscription_id, string("sub-1"))
}

@(private)
_subscription_resource_handler :: proc(uri: string, allocator: runtime.Allocator) -> Resource_Result {
	return resource_ok("ok")
}

@(private)
_subscription_prompt_handler :: proc(args: map[string]string, allocator: runtime.Allocator) -> []Prompt_Message {
	return nil
}

@(private)
_subscription_test_server :: proc(t: ^testing.T, s: ^Server, subscriptions: ^_Fake_Subscriptions, tasks: ^_Fake_Task_Store, with_tasks: bool) {
	subscriptions.handler = Subscription_Handler{
		user_data = subscriptions,
		capabilities = Subscription_Capabilities{
			tools_list_changed = true,
			prompts_list_changed = true,
			resources_list_changed = true,
			resource_updates = true,
			task_updates = true,
		},
		listen = _fake_subscription_listen,
		cancel = _fake_subscription_cancel,
	}
	config := Server_Config{
		name = "subscriptions",
		version = "1",
		subscriptions = &subscriptions.handler,
	}
	if with_tasks { config.task_store = &tasks.store }
	testing.expect_value(t, init(s, config, context.allocator), Init_Error.None)
	testing.expect_value(t, register_resource(s, Resource_Def{
		uri = "test://resource",
		name = "Resource",
		simple_handler = _subscription_resource_handler,
	}), Registration_Error.None)
	testing.expect_value(t, register_prompt(s, Prompt_Def{
		name = "prompt",
		simple_handler = _subscription_prompt_handler,
	}), Registration_Error.None)
}

@(test)
subscriptions_ack_filters_events_cancellation_and_close :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tasks: _Fake_Task_Store
	_fake_task_store_init(&tasks, context.allocator)
	defer runtime.arena_destroy(&tasks.arena)
	state: _Fake_Subscriptions
	s: Server
	_subscription_test_server(t, &s, &state, &tasks, true)
	defer destroy(&s)

	discover := _extension_payload("0", "server/discover", `{}`)
	discover_response, _ := _extension_dispatch(&s, discover)
	_expect_fragments(t, discover_response, []string{
		`"tools":{"listChanged":true}`,
		`"resources":{"subscribe":true,"listChanged":true}`,
		`"prompts":{"listChanged":true}`,
		`"extensions":{"io.modelcontextprotocol/tasks":{}}`,
	})
	legacy_initialize := `{"jsonrpc":"2.0","id":90,"method":"initialize","params":{}}`
	legacy_response, _ := _extension_dispatch(&s, legacy_initialize)
	_expect_fragments(t, legacy_response, []string{`"capabilities":{"tools":{},"resources":{},"prompts":{}}`})

	listen := _extension_payload(`"sub-1"`, "subscriptions/listen", _TASKS_CLIENT_CAPABILITIES, `,"notifications":{"toolsListChanged":true,"promptsListChanged":false,"resourcesListChanged":true,"resourceSubscriptions":["test://resource"],"taskIds":["task-1"]}`)
	ack, status := _extension_dispatch(&s, listen)
	testing.expect_value(t, status, Dispatch_Status.Subscription)
	_expect_fragments(t, ack, []string{
		`"method":"notifications/subscriptions/acknowledged"`,
		`"io.modelcontextprotocol/subscriptionId":"sub-1"`,
		`"toolsListChanged":true`,
		`"resourcesListChanged":true`,
		`"resourceSubscriptions":["test://resource"]`,
		`"taskIds":["task-1"]`,
	})
	testing.expect(t, !strings.contains(ack, `"promptsListChanged"`))
	testing.expect(t, !strings.contains(ack, "test://extra"))
	testing.expect_value(t, state.listen_calls, 1)
	testing.expect(t, state.saw_tools && state.saw_resources)
	testing.expect_value(t, state.saw_resource_count, 1)
	testing.expect_value(t, state.saw_task_count, 1)

	event, ok := build_subscription_notification(string("sub-1"), "notifications/resources/updated", `{"uri":"test://resource","_meta":{"trace":"abc"}}`, context.temp_allocator)
	testing.expect(t, ok)
	_expect_fragments(t, event, []string{
		`"method":"notifications/resources/updated"`,
		`"uri":"test://resource"`,
		`"trace":"abc"`,
		`"io.modelcontextprotocol/subscriptionId":"sub-1"`,
	})
	list_event, list_ok := build_subscription_notification(i64(7), "notifications/tools/list_changed", "", context.temp_allocator)
	testing.expect(t, list_ok)
	_expect_fragments(t, list_event, []string{`"method":"notifications/tools/list_changed"`, `"io.modelcontextprotocol/subscriptionId":7`})
	_, bad_method := build_subscription_notification(i64(7), "tools/list", `{}`, context.temp_allocator)
	testing.expect(t, !bad_method)
	_, bad_params := build_subscription_notification(i64(7), "notifications/tools/list_changed", `[]`, context.temp_allocator)
	testing.expect(t, !bad_params)

	closed, close_ok := build_subscription_closed_response(i64(9007199254740993), context.temp_allocator)
	testing.expect(t, close_ok)
	_expect_fragments(t, closed, []string{
		`"id":9007199254740993`,
		`"resultType":"complete"`,
		`"io.modelcontextprotocol/subscriptionId":9007199254740993`,
	})

	cancel := `{"jsonrpc":"2.0","method":"notifications/cancelled","params":{` + MODERN_META + `,"requestId":"sub-1"}}`
	cancel_response, cancel_status := _extension_dispatch(&s, cancel)
	testing.expect_value(t, cancel_status, Dispatch_Status.Notification)
	testing.expect_value(t, cancel_response, "")
	testing.expect_value(t, state.cancel_calls, 1)
	testing.expect(t, state.cancel_string_ok)
	legacy_cancel := `{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"sub-1"}}`
	_, legacy_cancel_status := _extension_dispatch(&s, legacy_cancel)
	testing.expect_value(t, legacy_cancel_status, Dispatch_Status.Notification)
	testing.expect_value(t, state.cancel_calls, 1)

	invalid := _extension_payload("2", "subscriptions/listen", `{}`, `,"notifications":{"toolsListChanged":"yes"}`)
	invalid_response, _ := _extension_dispatch(&s, invalid)
	testing.expect(t, strings.contains(invalid_response, `"code":-32602`))
	testing.expect_value(t, state.listen_calls, 1)

	missing_task_cap := _extension_payload("3", "subscriptions/listen", `{}`, `,"notifications":{"taskIds":["task-1"]}`)
	missing_task_response, _ := _extension_dispatch(&s, missing_task_cap)
	testing.expect(t, strings.contains(missing_task_response, `"code":-32021`))
	testing.expect_value(t, state.listen_calls, 1)

	state.fail_listen = true
	failed := _extension_payload("4", "subscriptions/listen", `{}`, `,"notifications":{"toolsListChanged":true}`)
	failed_response, _ := _extension_dispatch(&s, failed)
	_expect_fragments(t, failed_response, []string{`"code":-32603`, `"listen failed"`})
	state.fail_listen = false

	legacy_listen := `{"jsonrpc":"2.0","id":5,"method":"subscriptions/listen","params":{"notifications":{"toolsListChanged":true}}}`
	legacy_listen_response, _ := _extension_dispatch(&s, legacy_listen)
	testing.expect(t, strings.contains(legacy_listen_response, `"code":-32601`))
}

@(test)
subscriptions_without_task_store_omit_task_ids :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tasks: _Fake_Task_Store
	state: _Fake_Subscriptions
	s: Server
	_subscription_test_server(t, &s, &state, &tasks, false)
	defer destroy(&s)

	listen := _extension_payload("1", "subscriptions/listen", _TASKS_CLIENT_CAPABILITIES, `,"notifications":{"taskIds":["task-1"],"toolsListChanged":true}`)
	ack, status := _extension_dispatch(&s, listen)
	testing.expect_value(t, status, Dispatch_Status.Subscription)
	testing.expect(t, strings.contains(ack, `"toolsListChanged":true`))
	testing.expect(t, !strings.contains(ack, `"taskIds"`))
	testing.expect_value(t, state.saw_task_count, 0)
}

@(test)
subscriptions_capability_gates_acknowledged_filters :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tasks: _Fake_Task_Store
	state: _Fake_Subscriptions
	s: Server
	_subscription_test_server(t, &s, &state, &tasks, false)
	defer destroy(&s)
	s.subscriptions.capabilities.resource_updates = false
	s.subscriptions.capabilities.task_updates = false

	listen := _extension_payload("1", "subscriptions/listen", _TASKS_CLIENT_CAPABILITIES, `,"notifications":{"resourceSubscriptions":["test://resource"],"taskIds":["task-1"],"toolsListChanged":true}`)
	ack, status := _extension_dispatch(&s, listen)
	testing.expect_value(t, status, Dispatch_Status.Subscription)
	testing.expect(t, strings.contains(ack, `"toolsListChanged":true`))
	testing.expect(t, !strings.contains(ack, `"resourceSubscriptions"`))
	testing.expect(t, !strings.contains(ack, `"taskIds"`))
	testing.expect_value(t, state.saw_resource_count, 0)
	testing.expect_value(t, state.saw_task_count, 0)
}

@(test)
subscriptions_require_a_listen_callback :: proc(t: ^testing.T) {
	handler := Subscription_Handler{}
	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "bad", version = "1", subscriptions = &handler}, context.allocator), Init_Error.Invalid_Config)
}
