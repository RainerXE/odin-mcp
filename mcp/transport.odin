// transport.odin — newline-delimited JSON for the MCP stdio transport.
package mcp

import "base:runtime"
import "core:bufio"
import "core:io"
import "core:os"

// Read_Status reports the outcome of one bounded read from a stdio stream.
Read_Status :: enum {
	Ok,         // a complete non-empty message is available
	Empty,      // blank line — skip and continue reading
	Too_Large,  // line exceeded the limit and was discarded up to its newline
	Eof,        // input stream closed
	Error,      // unrecoverable I/O error
}

// read_message_bounded reads one newline-delimited message from reader.
// At most max_bytes of message content (excluding the line terminator) is
// buffered; lines longer than that are discarded without unbounded allocation.
// Returns the message bytes on status == .Ok, allocated with allocator.
read_message_bounded :: proc(
	reader:    ^bufio.Reader,
	allocator: runtime.Allocator,
	max_bytes: int,
) -> (json_bytes: []u8, status: Read_Status) {
	limit := max_bytes
	if limit <= 0 {
		limit = DEFAULT_MAX_MESSAGE_BYTES
	}

	line: [dynamic]u8
	line.allocator = allocator
	over_limit := false
	saw_any := false

	for {
		frag, err := bufio.reader_read_slice(reader, '\n')
		if len(frag) > 0 {
			saw_any = true
		}

		if err == nil {
			// frag includes the terminating newline.
			content := frag[:len(frag)-1]
			if !over_limit {
				if len(line) + len(content) > limit {
					over_limit = true
					clear(&line)
				} else {
					append(&line, ..content)
				}
			}
			if over_limit {
				delete(line)
				return nil, .Too_Large
			}
			return _finish_line(&line, allocator)
		}

		if err == .Buffer_Full {
			if !over_limit {
				if len(line) + len(frag) > limit {
					over_limit = true
					clear(&line)
				} else {
					append(&line, ..frag)
				}
			}
			continue
		}

		// EOF or another I/O error. Process a trailing unterminated line if
		// any bytes were received, otherwise report the stream outcome.
		if len(frag) > 0 {
			if !over_limit {
				if len(line) + len(frag) > limit {
					over_limit = true
					clear(&line)
				} else {
					append(&line, ..frag)
				}
			}
		}

		if over_limit {
			delete(line)
			return nil, .Too_Large
		}
		if len(line) > 0 || saw_any {
			return _finish_line(&line, allocator)
		}
		delete(line)
		if err == .EOF {
			return nil, .Eof
		}
		return nil, .Error
	}
}

@(private)
_finish_line :: proc(line: ^[dynamic]u8, allocator: runtime.Allocator) -> (json_bytes: []u8, status: Read_Status) {
	n := len(line)
	if n > 0 && line[n-1] == '\r' {
		n -= 1
	}

	// Treat empty and whitespace-only lines as blank frames to skip.
	blank := true
	for i in 0 ..< n {
		switch line[i] {
		case ' ', '\t', '\r':
			continue
		case:
			blank = false
		}
		if !blank {
			break
		}
	}

	if blank {
		delete(line^)
		return nil, .Empty
	}

	out := make([]u8, n, allocator)
	copy(out, line^[:n])
	delete(line^)
	return out, .Ok
}

// read_message reads one newline-delimited MCP message from reader using the
// default size limit. Returns ok=false on EOF, empty message, oversize line,
// or I/O error.
read_message :: proc(reader: ^bufio.Reader, allocator: runtime.Allocator) -> (json_bytes: []u8, ok: bool) {
	data, status := read_message_bounded(reader, allocator, DEFAULT_MAX_MESSAGE_BYTES)
	if status != .Ok {
		return nil, false
	}
	return data, true
}

// write_message writes one JSON message followed by a newline to stdout.
// json_bytes must be the complete JSON payload.
write_message :: proc(json_bytes: []u8) -> bool {
	w := os.to_writer(os.stdout)
	_, err1 := io.write(w, json_bytes)
	_, err2 := io.write_string(w, "\n")
	return err1 == nil && err2 == nil
}

// write_string_message is a convenience wrapper for string payloads.
write_string_message :: proc(s: string) -> bool {
	return write_message(transmute([]u8)s)
}
