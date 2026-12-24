// observer.odin — Optional, allocation-free-when-disabled observability hooks.
package mcp

import "core:encoding/json"
import "core:strings"

Request_Event :: struct {
    ctx: ^Request_Context,
    method:  string,
    payload: string,
}

Tool_Event :: struct {
    ctx:    ^Request_Context,
    tool_name:  string,
    elapsed_ms: int,
    is_error:   bool,
    payload:    string,
}

Error_Event :: struct {
    ctx: ^Request_Context,
    code:    int,
    message: string,
    payload: string,
}

Response_Event :: struct {
    ctx: ^Request_Context,
    payload: string,
}

Request_Callback  :: #type proc(user_data: rawptr, event: Request_Event)
Tool_Callback     :: #type proc(user_data: rawptr, event: Tool_Event)
Error_Callback    :: #type proc(user_data: rawptr, event: Error_Event)
Response_Callback :: #type proc(user_data: rawptr, event: Response_Event)
Redact_Callback   :: #type proc(user_data: rawptr, field: string, value: string) -> string

Observer :: struct {
    user_data:       rawptr,
    on_request:      Request_Callback,
    on_validated:    Request_Callback,
    on_tool_start:   Tool_Callback,
    on_tool_end:     Tool_Callback,
    on_cancelled:    Request_Callback,
    on_error:        Error_Callback,
    on_response:     Response_Callback,
    capture_payload: bool,
    redact:          Redact_Callback,
}

@(private)
_observer_payload :: proc(s: ^MCPServer, field: string, payload: string) -> string {
	if s == nil || s.observer == nil || !s.observer.capture_payload || payload == "" {
		return ""
	}
	if s.observer.redact != nil {
		return s.observer.redact(s.observer.user_data, field, payload)
	}
	return payload
}

@(private)
_observer_request :: proc(s: ^MCPServer, ctx: ^Request_Context, method: string, payload: string, validated: bool = false) {
	if s == nil || s.observer == nil { return }
	callback := s.observer.on_request
	if validated { callback = s.observer.on_validated }
	if callback == nil { return }
	callback(s.observer.user_data, Request_Event{
		ctx = ctx,
		method = method,
		payload = _observer_payload(s, "request", payload),
	})
}

@(private)
_observer_cancelled :: proc(s: ^MCPServer, ctx: ^Request_Context, payload: string) {
	if s == nil || s.observer == nil || s.observer.on_cancelled == nil { return }
	s.observer.on_cancelled(s.observer.user_data, Request_Event{
		ctx = ctx,
		method = "notifications/cancelled",
		payload = _observer_payload(s, "cancelled", payload),
	})
}

@(private)
_observer_tool :: proc(s: ^MCPServer, ctx: ^Request_Context, tool_name: string, elapsed_ms: int, is_error: bool, payload: string, start: bool) {
	if s == nil || s.observer == nil { return }
	callback := s.observer.on_tool_end
	if start { callback = s.observer.on_tool_start }
	if callback == nil { return }
	callback(s.observer.user_data, Tool_Event{
		ctx = ctx,
		tool_name = tool_name,
		elapsed_ms = elapsed_ms,
		is_error = is_error,
		payload = _observer_payload(s, "tool", payload),
	})
}

@(private)
_observer_error :: proc(s: ^MCPServer, ctx: ^Request_Context, code: int, message: string, payload: string) {
	if s == nil || s.observer == nil || s.observer.on_error == nil { return }
	s.observer.on_error(s.observer.user_data, Error_Event{
		ctx = ctx,
		code = code,
		message = message,
		payload = _observer_payload(s, "error", payload),
	})
}

@(private)
_observer_response :: proc(s: ^MCPServer, ctx: ^Request_Context, response: string) {
	if s == nil || s.observer == nil { return }

	// Error envelopes are parsed only when an error callback is installed.
	if s.observer.on_error != nil && strings.contains(response, `"error":`) {
		value, parse_err := json.parse_string(response, allocator = context.temp_allocator)
		if parse_err == nil {
			if root, root_ok := value.(json.Object); root_ok {
				if error_value, has_error := root["error"]; has_error {
					if error_obj, error_ok := error_value.(json.Object); error_ok {
						code := 0
						if code_value, has_code := error_obj["code"]; has_code {
							switch v in code_value {
							case json.Integer: code = int(v)
							case json.Float:   code = int(v)
							case json.Null, json.Boolean, json.String, json.Array, json.Object:
							}
						}
						message := ""
						if message_value, has_message := error_obj["message"]; has_message {
							if text, text_ok := message_value.(json.String); text_ok {
								message = string(text)
							}
						}
						_observer_error(s, ctx, code, message, response)
					}
				}
			}
		}
	}

	if s.observer.on_response != nil {
		s.observer.on_response(s.observer.user_data, Response_Event{
			ctx = ctx,
			payload = _observer_payload(s, "response", response),
		})
	}
}
