// stdio.odin — Optional synchronous and host-callback stdio adapters.
package mcp

import "core:bufio"
import "core:encoding/json"
import "core:os"

Stdio_Message_Kind :: enum {
	Request,
	Notification,
	Cancellation,
	Invalid,
	Too_Large,
}

// Stdio_Message is borrowed from the adapter's current input frame. All fields
// remain valid only for the duration of the callback; asynchronous hosts must
// copy the bytes and any strings or IDs they need to retain.
Stdio_Message :: struct {
	raw:                []u8,
	method:             string,
	id:                 Request_ID,
	cancellation_id:    Request_ID,
	has_cancellation_id: bool,
	kind:               Stdio_Message_Kind,
}

Stdio_Message_Callback :: #type proc(user_data: rawptr, message: Stdio_Message)

@(private)
_stdio_message_from_bytes :: proc(raw: []u8) -> Stdio_Message {
	message := Stdio_Message{raw = raw, kind = .Invalid}
	value, parse_err := json.parse(raw, parse_integers = true, allocator = context.temp_allocator)
	if parse_err != nil { return message }
	req, ok := _extract_request(value)
	if !ok { return message }

	message.method = req.method
	message.id = req.id
	if req.method == "notifications/cancelled" {
		message.kind = .Cancellation
		cancellation_id, has_id := _cancellation_id_from_params(req.params)
		message.cancellation_id = cancellation_id
		message.has_cancellation_id = has_id
		return message
	}
	message.kind = .Notification if req.id == nil else .Request
	return message
}

@(private)
_stdio_progress_write :: proc(user_data: rawptr, token: string, current: i64, total: i64, message: string) {
	notification := build_progress_notification(token, current, total, message, context.temp_allocator)
	write_string_message(notification)
}

// _serve_stdio_impl shares bounded framing between the synchronous convenience
// adapter and the host-callback adapter. A nil callback selects synchronous
// dispatch; a non-nil callback receives frames without library dispatch or
// response writes.
@(private)
_serve_stdio_impl :: proc(s: ^Server, callback: Stdio_Message_Callback, user_data: rawptr) {
	if s == nil { return }
	buf := make([]u8, BUFIO_SIZE)
	defer delete(buf)

	reader: bufio.Reader
	bufio.reader_init_with_buf(&reader, os.to_reader(os.stdin), buf)
	defer bufio.reader_destroy(&reader)

	for {
		defer free_all(context.temp_allocator)

		max_bytes := s.max_message_bytes
		if max_bytes <= 0 { max_bytes = DEFAULT_MAX_MESSAGE_BYTES }
		raw, status := read_message_bounded(&reader, context.temp_allocator, max_bytes)
		switch status {
		case .Ok:
			// Dispatch or deliver below.
		case .Empty:
			continue
		case .Too_Large:
			if callback != nil {
				callback(user_data, Stdio_Message{kind = .Too_Large})
			} else {
				write_string_message(build_error_response({}, ERR_INVALID_REQUEST,
					"message exceeds maximum size", context.temp_allocator))
			}
			continue
		case .Eof, .Error:
			break
		}
		if status != .Ok { break }

		if callback != nil {
			callback(user_data, _stdio_message_from_bytes(raw))
			continue
		}

		ctx := Request_Context{
			allocator = context.temp_allocator,
			server_user_data = s.user_context,
			progress = _stdio_progress_write,
		}
		response, dispatch_status := dispatch(s, raw, &ctx)
		if dispatch_status == .Subscription {
			write_string_message(response)
			continue
		}
		if dispatch_status == .Ok && request_cancellation_status(&ctx) != .Cancelled {
			write_string_message(response)
		}
	}
}

// serve_stdio blocks on stdin until EOF or an unrecoverable I/O error. The
// host retains ownership of server teardown; this adapter creates no threads,
// listeners, global state, or process-wide configuration.
serve_stdio :: proc(s: ^Server) {
	_serve_stdio_impl(s, nil, nil)
}

// serve_stdio_with_callback reads bounded stdio frames and delivers them to the
// host without dispatching them or writing responses. The host owns execution,
// cancellation routing, response writing, and any worker threads. Frame bytes
// and parsed fields are borrowed only for the callback; copy them before
// returning to retain them. Blank frames are skipped. Oversized frames are
// delivered as .Too_Large with no raw bytes so the host can choose its error
// response and synchronize it with worker output.
serve_stdio_with_callback :: proc(s: ^Server, callback: Stdio_Message_Callback, user_data: rawptr) {
	if callback == nil { return }
	_serve_stdio_impl(s, callback, user_data)
}
