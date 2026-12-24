// stdio.odin — Optional synchronous stdio adapter over the core dispatch seam.
package mcp

import "core:bufio"
import "core:os"

// serve_stdio blocks on stdin until EOF or an unrecoverable I/O error. The
// host retains ownership of server teardown; this adapter creates no threads,
// listeners, global state, or process-wide configuration.
serve_stdio :: proc(s: ^Server) {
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
			// Dispatch below.
		case .Empty:
			continue
		case .Too_Large:
			write_string_message(build_error_response({}, ERR_INVALID_REQUEST,
				"message exceeds maximum size", context.temp_allocator))
			continue
		case .Eof, .Error:
			break
		}
		if status != .Ok { break }

		ctx := Request_Context{
			allocator = context.temp_allocator,
			server_user_data = s.user_context,
		}
		response, dispatch_status := dispatch(s, raw, &ctx)
		if dispatch_status == .Ok {
			write_string_message(response)
		}
	}
}
