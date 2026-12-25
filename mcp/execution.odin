// execution.odin — Cooperative cancellation, deadlines, progress, and ID helpers.
package mcp

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

// Cancellation_Token is host-owned and safe to cancel from another thread.
// Its zero value means that cancellation has not been requested.
Cancellation_Token :: struct {
	cancelled: bool,
}

Cancellation_Status :: enum {
	None,
	Cancelled,
	Deadline_Exceeded,
}

Progress_Callback :: #type proc(
	user_data: rawptr,
	token: string,
	current: i64,
	total: i64,
	message: string,
)

cancellation_token_init :: proc(token: ^Cancellation_Token) {
	if token != nil {
		sync.atomic_store(&token.cancelled, false)
	}
}

cancellation_token_cancel :: proc(token: ^Cancellation_Token) {
	if token != nil {
		sync.atomic_store(&token.cancelled, true)
	}
}

cancellation_token_is_cancelled :: proc(token: ^Cancellation_Token) -> bool {
	return token != nil && sync.atomic_load(&token.cancelled)
}

// request_cancellation_status polls cooperative cancellation and the optional
// deadline. A zero deadline means that no deadline was supplied.
request_cancellation_status :: proc(ctx: ^Request_Context) -> Cancellation_Status {
	if ctx == nil { return .None }
	if cancellation_token_is_cancelled(ctx.cancellation) { return .Cancelled }
	if ctx.deadline != (time.Time{}) && time.diff(time.now(), ctx.deadline) <= 0 {
		return .Deadline_Exceeded
	}
	return .None
}

request_cancellation_requested :: proc(ctx: ^Request_Context) -> bool {
	return request_cancellation_status(ctx) != .None
}

// report_progress delivers one progress update synchronously to the host.
// It is a no-op when the request has no progress token or callback.
report_progress :: proc(ctx: ^Request_Context, current: i64, total: i64, message: string) {
	if ctx == nil || ctx.progress == nil || ctx.progress_token == "" { return }
	ctx.progress(ctx.progress_user_data, ctx.progress_token, current, total, message)
}

// build_progress_notification builds a JSON-RPC progress notification. The
// caller owns the returned string and decides when and where to write it.
build_progress_notification :: proc(token: string, current: i64, total: i64, message: string, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","method":"notifications/progress","params":{"progressToken":`)
	json_escape_string(&b, token)
	strings.write_string(&b, `,"progress":`)
	fmt.sbprint(&b, current)
	strings.write_string(&b, `,"total":`)
	fmt.sbprint(&b, total)
	if message != "" {
		strings.write_string(&b, `,"message":`)
		json_escape_string(&b, message)
	}
	strings.write_string(&b, `}}`)
	return strings.to_string(b)
}

@(private)
_i64_float_equal :: proc(integer: i64, floating: f64) -> bool {
	if floating < f64(min(i64)) || floating >= f64(max(i64)) { return false }
	converted := i64(floating)
	return floating == f64(converted) && integer == converted
}

// request_id_equal compares JSON-RPC IDs without conflating string and numeric
// IDs. Integer and floating-point representations of the same exactly
// representable number compare equal, which lets hosts route cancellation
// across parser representations without rounding large IDs into false matches.
request_id_equal :: proc(a: Request_ID, b: Request_ID) -> bool {
	if a == nil || b == nil { return a == nil && b == nil }
	switch av in a {
	case i64:
		switch bv in b {
		case i64:  return av == bv
		case f64:  return _i64_float_equal(av, bv)
		case string: return false
		case:      return false
		}
	case f64:
		switch bv in b {
		case i64:  return _i64_float_equal(bv, av)
		case f64:  return av == bv
		case string: return false
		case:      return false
		}
	case string:
		bv, ok := b.(string)
		return ok && av == bv
	case:
		return false
	}
	return false
}

@(private)
_rpcid_from_json :: proc(value: json.Value) -> (Request_ID, bool) {
	switch typed in value {
	case json.Integer: return i64(typed), true
	case json.Float:   return f64(typed), true
	case json.String:  return string(typed), true
	case json.Null, json.Boolean, json.Array, json.Object:
		return {}, false
	}
	return {}, false
}

@(private)
_cancellation_id_from_params :: proc(params: json.Value) -> (Request_ID, bool) {
	obj, ok := params.(json.Object)
	if !ok { return {}, false }
	value, exists := obj["requestId"]
	if !exists { return {}, false }
	return _rpcid_from_json(value)
}

// cancellation_request_id parses a raw cancellation notification for hosts
// using a transport other than the split stdio adapter. The boolean is true
// only for a valid notifications/cancelled message with a valid target ID.
// String IDs borrow from allocations made with allocator.
cancellation_request_id :: proc(request_bytes: []u8, allocator: runtime.Allocator) -> (Request_ID, bool) {
	if allocator.procedure == nil { return {}, false }
	value, parse_err := json.parse(request_bytes, parse_integers = true, allocator = allocator)
	if parse_err != nil { return {}, false }
	req, ok := _extract_request(value)
	if !ok || req.method != "notifications/cancelled" { return {}, false }
	return _cancellation_id_from_params(req.params)
}

@(private)
_progress_token_string :: proc(value: json.Value, allocator: runtime.Allocator) -> string {
	switch typed in value {
	case json.String:
		return string(typed)
	case json.Integer:
		return fmt.aprintf("%d", i64(typed), allocator = allocator)
	case json.Float:
		return fmt.aprintf("%g", f64(typed), allocator = allocator)
	case json.Null, json.Boolean, json.Array, json.Object:
		return ""
	}
	return ""
}

@(private)
_extract_progress_token :: proc(req: MCPRequest, allocator: runtime.Allocator) -> string {
	params, ok := req.params.(json.Object)
	if !ok { return "" }
	meta_value, exists := params["_meta"]
	if !exists { return "" }
	meta, meta_ok := meta_value.(json.Object)
	if !meta_ok { return "" }
	if value, exists := meta[MCP_PROGRESS_TOKEN_META_KEY]; exists {
		return _progress_token_string(value, allocator)
	}
	if value, exists := meta["progressToken"]; exists {
		return _progress_token_string(value, allocator)
	}
	return ""
}
