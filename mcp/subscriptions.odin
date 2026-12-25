package mcp

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

Subscription_Filter :: struct {
	tools_list_changed:     bool,
	prompts_list_changed:   bool,
	resources_list_changed: bool,
	resource_subscriptions: []string,
	task_ids:               []string,
}

Subscription_Capabilities :: struct {
	tools_list_changed:     bool,
	prompts_list_changed:   bool,
	resources_list_changed: bool,
	resource_updates:       bool,
	task_updates:           bool,
}

Subscription_Listen_Result :: struct {
	acknowledged:  Subscription_Filter,
	error_message: string,
}

// The listen callback registers host-owned stream state. It must not emit an
// event until dispatch has returned and the host has written the acknowledgement.
// IDs and slices are borrowed; copy them for active stream state.
Subscription_Listen_Callback :: #type proc(
	user_data: rawptr,
	subscription_id: Request_ID,
	requested: Subscription_Filter,
	ctx: ^Request_Context,
) -> Subscription_Listen_Result

// Every valid modern notifications/cancelled target ID is forwarded; the host
// decides whether it belongs to an active subscription. Legacy cancellations
// are not routed to subscription handlers.
Subscription_Cancel_Callback :: #type proc(user_data: rawptr, subscription_id: Request_ID, ctx: ^Request_Context)

Subscription_Handler :: struct {
	user_data:     rawptr,
	capabilities:  Subscription_Capabilities,
	listen:        Subscription_Listen_Callback,
	cancel:        Subscription_Cancel_Callback,
}

@(private)
_subscription_capabilities :: proc(s: ^MCPServer) -> Subscription_Capabilities {
	if s == nil || s.subscriptions == nil { return Subscription_Capabilities{} }
	return s.subscriptions.capabilities
}

@(private)
_parse_string_array :: proc(value: json.Value, field: string, allocator: runtime.Allocator) -> ([]string, string) {
	array, ok := value.(json.Array)
	if !ok { return nil, fmt.aprintf("%s must be an array", field, allocator = allocator) }
	out := make([]string, len(array), allocator)
	for item, i in array {
		text, is_string := item.(json.String)
		if !is_string || len(string(text)) == 0 {
			return nil, fmt.aprintf("%s must contain only non-empty strings", field, allocator = allocator)
		}
		out[i] = string(text)
	}
	return out, ""
}

@(private)
_parse_subscription_filter :: proc(params: json.Value, allocator: runtime.Allocator) -> (Subscription_Filter, string) {
	obj, ok := params.(json.Object)
	if !ok { return Subscription_Filter{}, "params must be an object" }
	value, exists := obj["notifications"]
	if !exists { return Subscription_Filter{}, "missing 'notifications' in params" }
	notifications, notifications_ok := value.(json.Object)
	if !notifications_ok { return Subscription_Filter{}, "'notifications' must be an object" }

	filter: Subscription_Filter
	if value, exists := notifications["toolsListChanged"]; exists {
		enabled, is_bool := value.(json.Boolean)
		if !is_bool { return Subscription_Filter{}, "toolsListChanged must be a boolean" }
		filter.tools_list_changed = bool(enabled)
	}
	if value, exists := notifications["promptsListChanged"]; exists {
		enabled, is_bool := value.(json.Boolean)
		if !is_bool { return Subscription_Filter{}, "promptsListChanged must be a boolean" }
		filter.prompts_list_changed = bool(enabled)
	}
	if value, exists := notifications["resourcesListChanged"]; exists {
		enabled, is_bool := value.(json.Boolean)
		if !is_bool { return Subscription_Filter{}, "resourcesListChanged must be a boolean" }
		filter.resources_list_changed = bool(enabled)
	}
	if value, exists := notifications["resourceSubscriptions"]; exists {
		uris, error_message := _parse_string_array(value, "resourceSubscriptions", allocator)
		if error_message != "" { return Subscription_Filter{}, error_message }
		filter.resource_subscriptions = uris
	}
	if value, exists := notifications["taskIds"]; exists {
		ids, error_message := _parse_string_array(value, "taskIds", allocator)
		if error_message != "" { return Subscription_Filter{}, error_message }
		filter.task_ids = ids
	}
	return filter, ""
}

@(private)
_supported_subscription_filter :: proc(requested: Subscription_Filter, capabilities: Subscription_Capabilities) -> Subscription_Filter {
	out: Subscription_Filter
	out.tools_list_changed = requested.tools_list_changed && capabilities.tools_list_changed
	out.prompts_list_changed = requested.prompts_list_changed && capabilities.prompts_list_changed
	out.resources_list_changed = requested.resources_list_changed && capabilities.resources_list_changed
	if capabilities.resource_updates { out.resource_subscriptions = requested.resource_subscriptions }
	if capabilities.task_updates { out.task_ids = requested.task_ids }
	return out
}

@(private)
_subscription_string_subset :: proc(acknowledged: []string, requested: []string, allocator: runtime.Allocator) -> []string {
	out := make([]string, len(acknowledged), allocator)
	count := 0
	for value in acknowledged {
		requested_value := false
		for candidate in requested {
			if value == candidate { requested_value = true; break }
		}
		if !requested_value { continue }
		duplicate := false
		for existing in out[:count] {
			if value == existing { duplicate = true; break }
		}
		if duplicate { continue }
		out[count] = value
		count += 1
	}
	return out[:count]
}

@(private)
_acknowledged_subscription_filter :: proc(requested: Subscription_Filter, acknowledged: Subscription_Filter, capabilities: Subscription_Capabilities, allocator: runtime.Allocator) -> Subscription_Filter {
	out: Subscription_Filter
	out.tools_list_changed = requested.tools_list_changed && acknowledged.tools_list_changed
	out.prompts_list_changed = requested.prompts_list_changed && acknowledged.prompts_list_changed
	out.resources_list_changed = requested.resources_list_changed && acknowledged.resources_list_changed
	if capabilities.resource_updates {
		out.resource_subscriptions = _subscription_string_subset(acknowledged.resource_subscriptions, requested.resource_subscriptions, allocator)
	}
	if capabilities.task_updates {
		out.task_ids = _subscription_string_subset(acknowledged.task_ids, requested.task_ids, allocator)
	}
	return out
}

@(private)
_write_subscription_filter :: proc(b: ^strings.Builder, filter: Subscription_Filter) {
	first := true
	if filter.tools_list_changed {
		_write_field_prefix(b, &first, "toolsListChanged")
		strings.write_string(b, "true")
	}
	if filter.prompts_list_changed {
		_write_field_prefix(b, &first, "promptsListChanged")
		strings.write_string(b, "true")
	}
	if filter.resources_list_changed {
		_write_field_prefix(b, &first, "resourcesListChanged")
		strings.write_string(b, "true")
	}
	if len(filter.resource_subscriptions) > 0 {
		_write_field_prefix(b, &first, "resourceSubscriptions")
		strings.write_byte(b, '[')
		for uri, i in filter.resource_subscriptions {
			if i > 0 { strings.write_byte(b, ',') }
			json_escape_string(b, uri)
		}
		strings.write_byte(b, ']')
	}
	if len(filter.task_ids) > 0 {
		_write_field_prefix(b, &first, "taskIds")
		strings.write_byte(b, '[')
		for id, i in filter.task_ids {
			if i > 0 { strings.write_byte(b, ',') }
			json_escape_string(b, id)
		}
		strings.write_byte(b, ']')
	}
}

@(private)
_build_subscription_acknowledged :: proc(id: Request_ID, filter: Subscription_Filter, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"_meta":{`)
	json_escape_string(&b, MCP_SUBSCRIPTION_ID_META_KEY)
	strings.write_byte(&b, ':')
	rpcid_to_json(&b, id)
	strings.write_string(&b, `},"notifications":{`)
	_write_subscription_filter(&b, filter)
	strings.write_string(&b, `}}}`)
	return strings.to_string(b)
}

@(private)
_handle_subscriptions_listen :: proc(s: ^MCPServer, id: RPCID, params: json.Value, ctx: ^Request_Context, acknowledged: ^bool) -> string {
	if ctx.protocol == .Legacy || s.subscriptions == nil || s.subscriptions.listen == nil {
		return _method_not_found_response(id, "subscriptions/listen")
	}
	requested, parse_error := _parse_subscription_filter(params, ctx.allocator)
	if parse_error != "" {
		return build_error_response(id, ERR_INVALID_PARAMS, parse_error, ctx.allocator)
	}
	if len(requested.task_ids) > 0 && !_client_extension_declared(ctx, MCP_TASKS_EXTENSION) {
		return _missing_capability_response(id, MCP_TASKS_EXTENSION, true, ctx.allocator)
	}

	capabilities := s.subscriptions.capabilities
	supported := _supported_subscription_filter(requested, capabilities)
	if !_task_store_configured(s.task_store) { supported.task_ids = nil }
	result := s.subscriptions.listen(s.subscriptions.user_data, id, supported, ctx)
	if result.error_message != "" {
		return build_error_response(id, ERR_INTERNAL_ERROR, result.error_message, ctx.allocator)
	}
	filter := _acknowledged_subscription_filter(supported, result.acknowledged, capabilities, ctx.allocator)
	if !_task_store_configured(s.task_store) { filter.task_ids = nil }
	if acknowledged != nil { acknowledged^ = true }
	return _build_subscription_acknowledged(id, filter, ctx.allocator)
}

@(private)
_route_subscription_cancellation :: proc(s: ^MCPServer, req: MCPRequest, ctx: ^Request_Context) {
	if s.subscriptions == nil || s.subscriptions.cancel == nil { return }
	id, ok := _cancellation_id_from_params(req.params)
	if !ok || id == nil { return }
	s.subscriptions.cancel(s.subscriptions.user_data, id, ctx)
}

@(private)
_rpcid_json_value :: proc(id: Request_ID) -> (json.Value, bool) {
	switch value in id {
	case i64:    return json.Integer(value), true
	case f64:    return json.Float(value), true
	case string: return json.String(value), true
	case:        return nil, false
	}
	return nil, false
}

// build_subscription_notification adds the exact subscription ID to params._meta
// and serializes one host-driven notification. params_json must be an object;
// empty params selects {}. The returned string belongs to allocator.
build_subscription_notification :: proc(subscription_id: Request_ID, method: string, params_json: string, allocator: runtime.Allocator) -> (string, bool) {
	if method == "" || !strings.has_prefix(method, "notifications/") || allocator.procedure == nil {
		return "", false
	}
	id_value, ok := _rpcid_json_value(subscription_id)
	if !ok { return "", false }
	fragment := params_json
	if fragment == "" { fragment = `{}` }
	value, parse_err := json.parse_string(fragment, parse_integers = true, allocator = allocator)
	if parse_err != nil { return "", false }
	params, is_object := value.(json.Object)
	if !is_object { return "", false }

	meta: json.Object
	if existing, has_meta := params["_meta"]; has_meta {
		meta, is_object = existing.(json.Object)
		if !is_object { return "", false }
	} else {
		meta = make(json.Object, allocator)
	}
	meta[MCP_SUBSCRIPTION_ID_META_KEY] = id_value
	params["_meta"] = meta
	encoded, marshal_err := json.marshal(params, allocator = allocator)
	if marshal_err != nil { return "", false }

	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","method":`)
	json_escape_string(&b, method)
	strings.write_string(&b, `,"params":`)
	strings.write_string(&b, string(encoded))
	strings.write_byte(&b, '}')
	return strings.to_string(b), true
}

// build_subscription_closed_response builds the graceful final response for a
// host-initiated subscription shutdown. It is not used for acknowledgement.
build_subscription_closed_response :: proc(subscription_id: Request_ID, allocator: runtime.Allocator) -> (string, bool) {
	_, ok := _rpcid_json_value(subscription_id)
	if !ok || allocator.procedure == nil { return "", false }
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"resultType":"complete","_meta":{`)
	json_escape_string(&b, MCP_SUBSCRIPTION_ID_META_KEY)
	strings.write_byte(&b, ':')
	rpcid_to_json(&b, subscription_id)
	strings.write_string(&b, `}}`)
	return build_success_response(subscription_id, strings.to_string(b), allocator), true
}
