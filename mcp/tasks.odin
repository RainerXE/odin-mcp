package mcp

import "base:runtime"
import "core:encoding/json"
import "core:strings"

@(private)
_task_method_error :: proc(s: ^MCPServer, id: RPCID, method: string, ctx: ^Request_Context) -> (response: string, failed: bool) {
	if ctx.protocol == .Legacy || !_task_store_configured(s.task_store) {
		return _method_not_found_response(id, method), true
	}
	if !_client_extension_declared(ctx, MCP_TASKS_EXTENSION) {
		return _missing_capability_response(id, MCP_TASKS_EXTENSION, true, ctx.allocator), true
	}
	return "", false
}

@(private)
_task_store_error_response :: proc(id: RPCID, result: Task_Store_Result, allocator: runtime.Allocator) -> string {
	code := ERR_INTERNAL_ERROR
	message := result.message
	switch result.status {
	case .Not_Found:
		code = ERR_INVALID_PARAMS
		if message == "" { message = "task not found" }
	case .Error:
		if message == "" { message = "task store error" }
	case .Ok:
		message = "invalid task store result"
	}
	return build_error_response(id, code, message, allocator)
}

@(private)
_task_id_from_params :: proc(params: json.Value) -> (task_id: string, error_message: string) {
	obj, ok := params.(json.Object)
	if !ok { return "", "params must be an object" }
	value, exists := obj["taskId"]
	if !exists { return "", "missing 'taskId' in params" }
	id, is_string := value.(json.String)
	if !is_string || len(string(id)) == 0 { return "", "'taskId' must be a non-empty string" }
	return string(id), ""
}

@(private)
_task_input_requests_error :: proc(id: RPCID, fragment: string, ctx: ^Request_Context, fallback: string) -> (response: string, failed: bool) {
	check := _check_input_requests(fragment, ctx)
	if check.missing_capability != "" {
		return _missing_capability_response(id, check.missing_capability, false, ctx.allocator), true
	}
	if !check.valid {
		message := check.message
		if message == "" { message = fallback }
		return build_error_response(id, ERR_INTERNAL_ERROR, message, ctx.allocator), true
	}
	return "", false
}

@(private)
_build_task_create_response :: proc(s: ^MCPServer, id: RPCID, result: Tool_Result, ctx: ^Request_Context) -> string {
	if ctx.protocol == .Legacy {
		return build_error_response(id, ERR_INTERNAL_ERROR, "task results require the modern protocol", ctx.allocator)
	}
	if !_client_extension_declared(ctx, MCP_TASKS_EXTENSION) {
		return _missing_capability_response(id, MCP_TASKS_EXTENSION, true, ctx.allocator)
	}
	if !_task_store_configured(s.task_store) {
		return build_error_response(id, ERR_INTERNAL_ERROR, "task store is not configured", ctx.allocator)
	}
	task, ok := _normalize_task(result.task, ctx.allocator, true)
	if !ok {
		return build_error_response(id, ERR_INTERNAL_ERROR, "invalid task result", ctx.allocator)
	}
	if response, failed := _task_input_requests_error(id, task.input_requests, ctx, "invalid task inputRequests"); failed {
		return response
	}
	store_result := s.task_store.create(s.task_store.user_data, task, ctx)
	if store_result.status != .Ok {
		return _task_store_error_response(id, store_result, ctx.allocator)
	}

	b := strings.builder_make(ctx.allocator)
	_write_task_fragment(&b, task, "task", false)
	return build_success_response(id, strings.to_string(b), ctx.allocator)
}

@(private)
_handle_tasks_get :: proc(s: ^MCPServer, id: RPCID, params: json.Value, ctx: ^Request_Context) -> string {
	if response, failed := _task_method_error(s, id, "tasks/get", ctx); failed {
		return response
	}
	task_id, param_error := _task_id_from_params(params)
	if param_error != "" {
		return build_error_response(id, ERR_INVALID_PARAMS, param_error, ctx.allocator)
	}
	task, store_result := s.task_store.get(s.task_store.user_data, task_id, ctx)
	if store_result.status != .Ok {
		return _task_store_error_response(id, store_result, ctx.allocator)
	}
	normalized, ok := _normalize_task(task, ctx.allocator, true)
	if !ok || normalized.task_id != task_id {
		return build_error_response(id, ERR_INTERNAL_ERROR, "host returned an invalid task", ctx.allocator)
	}
	if response, failed := _task_input_requests_error(id, normalized.input_requests, ctx, "host returned invalid inputRequests"); failed {
		return response
	}

	b := strings.builder_make(ctx.allocator)
	_write_task_fragment(&b, normalized, "complete", true)
	return build_success_response(id, strings.to_string(b), ctx.allocator)
}

@(private)
_handle_tasks_update :: proc(s: ^MCPServer, id: RPCID, params: json.Value, ctx: ^Request_Context) -> string {
	if response, failed := _task_method_error(s, id, "tasks/update", ctx); failed {
		return response
	}
	task_id, param_error := _task_id_from_params(params)
	if param_error != "" {
		return build_error_response(id, ERR_INVALID_PARAMS, param_error, ctx.allocator)
	}
	obj, ok := params.(json.Object)
	if !ok {
		return build_error_response(id, ERR_INVALID_PARAMS, "params must be an object", ctx.allocator)
	}
	responses, exists := obj["inputResponses"]
	if !exists {
		return build_error_response(id, ERR_INVALID_PARAMS, "missing 'inputResponses' in params", ctx.allocator)
	}
	if _, is_object := responses.(json.Object); !is_object {
		return build_error_response(id, ERR_INVALID_PARAMS, "'inputResponses' must be an object", ctx.allocator)
	}
	store_result := s.task_store.update(s.task_store.user_data, task_id, responses, ctx)
	if store_result.status != .Ok {
		return _task_store_error_response(id, store_result, ctx.allocator)
	}
	return build_success_response(id, `{"resultType":"complete"}`, ctx.allocator)
}

@(private)
_handle_tasks_cancel :: proc(s: ^MCPServer, id: RPCID, params: json.Value, ctx: ^Request_Context) -> string {
	if response, failed := _task_method_error(s, id, "tasks/cancel", ctx); failed {
		return response
	}
	task_id, param_error := _task_id_from_params(params)
	if param_error != "" {
		return build_error_response(id, ERR_INVALID_PARAMS, param_error, ctx.allocator)
	}
	store_result := s.task_store.cancel(s.task_store.user_data, task_id, ctx)
	if store_result.status != .Ok {
		return _task_store_error_response(id, store_result, ctx.allocator)
	}
	return build_success_response(id, `{"resultType":"complete"}`, ctx.allocator)
}
