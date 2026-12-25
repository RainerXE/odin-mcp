package mcp

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:sort"
import "core:strings"

// Task_Status is the host-owned execution state exposed by the Tasks extension.
Task_Status :: enum {
	Working,
	Input_Required,
	Completed,
	Cancelled,
	Failed,
}

// Task contains the standard task fields plus optional detailed polling
// payloads. Raw fragments must be JSON objects. An unset ttl_ms emits the
// required JSON null; poll_interval_ms is omitted when unset.
Task :: struct {
	task_id:          string,
	status:           Task_Status,
	status_message:   string,
	created_at:       string,
	last_updated_at:  string,
	ttl_ms:           Optional_Int,
	poll_interval_ms: Optional_Int,
	input_requests:   string,
	result_json:      string,
	error_json:       string,
	meta:             string,
}

Task_Store_Status :: enum {
	Ok,
	Not_Found,
	Error,
}

Task_Store_Result :: struct {
	status:  Task_Store_Status,
	message: string,
}

// Task store callbacks are synchronous host adapters. Creation must persist a
// copy before returning .Ok. Lookup results and strings must remain valid until
// dispatch returns. All other callback inputs are borrowed and must be copied
// by the host when retained.
Task_Create_Callback :: #type proc(user_data: rawptr, task: Task, ctx: ^Request_Context) -> Task_Store_Result
Task_Get_Callback    :: #type proc(user_data: rawptr, task_id: string, ctx: ^Request_Context) -> (task: Task, result: Task_Store_Result)
Task_Update_Callback :: #type proc(user_data: rawptr, task_id: string, input_responses: json.Value, ctx: ^Request_Context) -> Task_Store_Result
Task_Cancel_Callback :: #type proc(user_data: rawptr, task_id: string, ctx: ^Request_Context) -> Task_Store_Result

Task_Store :: struct {
	user_data: rawptr,
	create:    Task_Create_Callback,
	get:       Task_Get_Callback,
	update:    Task_Update_Callback,
	cancel:    Task_Cancel_Callback,
}

@(private)
_task_store_configured :: proc(store: ^Task_Store) -> bool {
	return store != nil && store.create != nil && store.get != nil && store.update != nil && store.cancel != nil
}

@(private)
_task_status_name :: proc(status: Task_Status) -> string {
	switch status {
	case .Working:        return "working"
	case .Input_Required: return "input_required"
	case .Completed:      return "completed"
	case .Cancelled:      return "cancelled"
	case .Failed:         return "failed"
	}
	return "working"
}

@(private)
_compact_json_object :: proc(fragment: string, allocator: runtime.Allocator) -> (string, bool) {
	if fragment == "" { return "", false }
	value, parse_err := json.parse_string(fragment, parse_integers = true, allocator = allocator)
	if parse_err != nil { return "", false }
	if _, is_object := value.(json.Object); !is_object { return "", false }
	encoded, marshal_err := json.marshal(value, allocator = allocator)
	if marshal_err != nil { return "", false }
	return string(encoded), true
}

// tool_input_required constructs a modern MRTR result. Empty input_requests
// omits that field; a non-empty request_state is echoed as opaque state. A
// handler can set has_request_state directly when an explicit empty state is
// required. At least one field must be present.
tool_input_required :: proc(input_requests_json: string, request_state: string, allocator: runtime.Allocator) -> (Tool_Result, bool) {
	if input_requests_json == "" && request_state == "" { return Tool_Result{}, false }
	compact := ""
	if input_requests_json != "" {
		ok: bool
		compact, ok = _compact_json_object(input_requests_json, allocator)
		if !ok { return Tool_Result{}, false }
	}
	return Tool_Result{
		kind = .Input_Required,
		input_requests = compact,
		request_state = request_state,
		has_request_state = request_state != "",
	}, true
}

@(private)
_normalize_task :: proc(task: Task, allocator: runtime.Allocator, detailed: bool) -> (Task, bool) {
	if task.task_id == "" || task.created_at == "" || task.last_updated_at == "" {
		return Task{}, false
	}
	if task.ttl_ms.set && task.ttl_ms.value < 0 { return Task{}, false }
	if task.poll_interval_ms.set && task.poll_interval_ms.value < 0 { return Task{}, false }

	out := task
	ok: bool
	if out.input_requests != "" {
		out.input_requests, ok = _compact_json_object(out.input_requests, allocator)
		if !ok { return Task{}, false }
	}
	if out.result_json != "" {
		out.result_json, ok = _compact_json_object(out.result_json, allocator)
		if !ok { return Task{}, false }
	}
	if out.error_json != "" {
		out.error_json, ok = _compact_json_object(out.error_json, allocator)
		if !ok { return Task{}, false }
	}
	if out.meta != "" {
		out.meta, ok = _compact_json_object(out.meta, allocator)
		if !ok { return Task{}, false }
	}

	if detailed {
		switch out.status {
		case .Input_Required:
			if out.input_requests == "" { return Task{}, false }
		case .Completed:
			if out.result_json == "" { return Task{}, false }
		case .Failed:
			if out.error_json == "" { return Task{}, false }
		case .Working, .Cancelled:
		}
	}
	return out, true
}

// tool_task constructs a task-augmented tool result. Status payloads and
// inputRequest structure are validated before persistence; every poll rechecks
// the polling client's capabilities. The host store's create callback must
// persist the task before dispatch returns the handle.
tool_task :: proc(task: Task, allocator: runtime.Allocator) -> (Tool_Result, bool) {
	normalized, ok := _normalize_task(task, allocator, true)
	if !ok { return Tool_Result{}, false }
	return Tool_Result{kind = .Task, task = normalized}, true
}

// request_input_response returns one MRTR response by key. The value is borrowed
// from the request allocator and remains valid only during the handler call.
request_input_response :: proc(ctx: ^Request_Context, key: string) -> (json.Value, bool) {
	if ctx == nil { return nil, false }
	responses, ok := ctx.input_responses.(json.Object)
	if !ok { return nil, false }
	value, exists := responses[key]
	return value, exists
}

@(private)
_extract_mrtr_params :: proc(req: MCPRequest, ctx: ^Request_Context) -> string {
	params, ok := req.params.(json.Object)
	if !ok { return "" }
	if value, exists := params["inputResponses"]; exists {
		if _, is_object := value.(json.Object); !is_object {
			return "inputResponses must be an object"
		}
		ctx.input_responses = value
	}
	if value, exists := params["requestState"]; exists {
		state, is_string := value.(json.String)
		if !is_string { return "requestState must be a string" }
		ctx.request_state = string(state)
	}
	return ""
}

@(private)
_client_capability_declared :: proc(ctx: ^Request_Context, capability: string) -> bool {
	if ctx == nil { return false }
	capabilities, ok := ctx.meta.client_capabilities.(json.Object)
	if !ok { return false }
	value, exists := capabilities[capability]
	if !exists { return false }
	_, is_object := value.(json.Object)
	return is_object
}

@(private)
_client_extension_declared :: proc(ctx: ^Request_Context, extension: string) -> bool {
	if ctx == nil { return false }
	capabilities, ok := ctx.meta.client_capabilities.(json.Object)
	if !ok { return false }
	extensions_value, exists := capabilities["extensions"]
	if !exists { return false }
	extensions, extensions_ok := extensions_value.(json.Object)
	if !extensions_ok { return false }
	value, value_exists := extensions[extension]
	if !value_exists { return false }
	_, is_object := value.(json.Object)
	return is_object
}

@(private)
_missing_capability_response :: proc(id: RPCID, capability: string, extension: bool, allocator: runtime.Allocator) -> string {
	data := strings.builder_make(allocator)
	strings.write_string(&data, `{"requiredCapabilities":`)
	if extension {
		strings.write_string(&data, `{"extensions":{`)
		json_escape_string(&data, capability)
		strings.write_string(&data, `:{}}}`)
	} else {
		strings.write_byte(&data, '{')
		json_escape_string(&data, capability)
		strings.write_string(&data, `:{}}`)
	}
	strings.write_byte(&data, '}')
	return build_error_response_with_data(id, ERR_MISSING_REQUIRED_CLIENT_CAPABILITY,
		"Missing required client capability", strings.to_string(data), allocator)
}

@(private)
_input_request_capability :: proc(method: string) -> (string, bool) {
	switch method {
	case "elicitation/create":   return "elicitation", true
	case "sampling/createMessage": return "sampling", true
	case "roots/list":           return "roots", true
	}
	return "", false
}

@(private)
_Input_Request_Check :: struct {
	valid:              bool,
	missing_capability: string,
	message:            string,
}

@(private)
_check_input_requests :: proc(fragment: string, ctx: ^Request_Context) -> _Input_Request_Check {
	if fragment == "" { return _Input_Request_Check{valid = true} }
	value, parse_err := json.parse_string(fragment, parse_integers = true, allocator = ctx.allocator)
	if parse_err != nil {
		return _Input_Request_Check{message = "inputRequests must be valid JSON"}
	}
	requests, ok := value.(json.Object)
	if !ok { return _Input_Request_Check{message = "inputRequests must be an object"} }
	keys := make([]string, len(requests), ctx.allocator)
	key_index := 0
	for key in requests {
		keys[key_index] = key
		key_index += 1
	}
	sort.quick_sort(keys)
	for key in keys {
		request_value := requests[key]
		request, is_object := request_value.(json.Object)
		if !is_object {
			return _Input_Request_Check{message = "each input request must be an object"}
		}
		method_value, has_method := request["method"]
		if !has_method { return _Input_Request_Check{message = "input request is missing method"} }
		method_json, is_string := method_value.(json.String)
		if !is_string { return _Input_Request_Check{message = "input request method must be a string"} }
		method := string(method_json)
		capability, supported := _input_request_capability(method)
		if !supported { return _Input_Request_Check{message = "unsupported input request method"} }
		params_value, has_params := request["params"]
		if has_params {
			if _, params_ok := params_value.(json.Object); !params_ok {
				return _Input_Request_Check{message = "input request params must be an object"}
			}
		} else if method != "roots/list" {
			return _Input_Request_Check{message = "input request is missing params"}
		}
		if !_client_capability_declared(ctx, capability) {
			return _Input_Request_Check{missing_capability = capability}
		}
	}
	return _Input_Request_Check{valid = true}
}

@(private)
_build_input_required_response :: proc(s: ^MCPServer, id: RPCID, result: Tool_Result, ctx: ^Request_Context) -> string {
	if ctx.protocol == .Legacy {
		return build_error_response(id, ERR_INTERNAL_ERROR, "input_required requires the modern protocol", ctx.allocator)
	}
	has_state := result.has_request_state || result.request_state != ""
	if result.input_requests == "" && !has_state {
		return build_error_response(id, ERR_INTERNAL_ERROR, "input_required needs inputRequests or requestState", ctx.allocator)
	}

	compact_requests := ""
	if result.input_requests != "" {
		ok: bool
		compact_requests, ok = _compact_json_object(result.input_requests, ctx.allocator)
		if !ok {
			return build_error_response(id, ERR_INTERNAL_ERROR, "inputRequests must be a JSON object", ctx.allocator)
		}
	}
	check := _check_input_requests(compact_requests, ctx)
	if check.missing_capability != "" {
		return _missing_capability_response(id, check.missing_capability, false, ctx.allocator)
	}
	if !check.valid {
		message := check.message
		if message == "" { message = "invalid inputRequests" }
		return build_error_response(id, ERR_INTERNAL_ERROR, message, ctx.allocator)
	}

	b := strings.builder_make(ctx.allocator)
	strings.write_string(&b, `{"resultType":"input_required"`)
	if compact_requests != "" {
		strings.write_string(&b, `,"inputRequests":`)
		strings.write_string(&b, compact_requests)
	}
	if has_state {
		strings.write_string(&b, `,"requestState":`)
		json_escape_string(&b, result.request_state)
	}
	if result.meta != "" {
		meta, ok := _compact_json_object(result.meta, ctx.allocator)
		if !ok { return build_error_response(id, ERR_INTERNAL_ERROR, "result _meta must be a JSON object", ctx.allocator) }
		strings.write_string(&b, `,"_meta":`)
		strings.write_string(&b, meta)
	}
	strings.write_byte(&b, '}')
	return build_success_response(id, strings.to_string(b), ctx.allocator)
}

@(private)
_write_task_fragment :: proc(b: ^strings.Builder, task: Task, result_type: string, detailed: bool) {
	strings.write_string(b, `{"resultType":`)
	json_escape_string(b, result_type)
	strings.write_string(b, `,"taskId":`)
	json_escape_string(b, task.task_id)
	strings.write_string(b, `,"status":`)
	json_escape_string(b, _task_status_name(task.status))
	if task.status_message != "" {
		strings.write_string(b, `,"statusMessage":`)
		json_escape_string(b, task.status_message)
	}
	strings.write_string(b, `,"createdAt":`)
	json_escape_string(b, task.created_at)
	strings.write_string(b, `,"lastUpdatedAt":`)
	json_escape_string(b, task.last_updated_at)
	strings.write_string(b, `,"ttlMs":`)
	if task.ttl_ms.set {
		fmt.sbprint(b, task.ttl_ms.value)
	} else {
		strings.write_string(b, "null")
	}
	if task.poll_interval_ms.set {
		strings.write_string(b, `,"pollIntervalMs":`)
		fmt.sbprint(b, task.poll_interval_ms.value)
	}
	if detailed {
		switch task.status {
		case .Input_Required:
			strings.write_string(b, `,"inputRequests":`)
			strings.write_string(b, task.input_requests)
		case .Completed:
			strings.write_string(b, `,"result":`)
			strings.write_string(b, task.result_json)
		case .Failed:
			strings.write_string(b, `,"error":`)
			strings.write_string(b, task.error_json)
		case .Working, .Cancelled:
		}
	}
	if task.meta != "" {
		strings.write_string(b, `,"_meta":`)
		strings.write_string(b, task.meta)
	}
	strings.write_byte(b, '}')
}
