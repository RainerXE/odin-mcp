package mcp

import "core:bufio"
import "core:strings"
import "core:testing"

@(private)
_make_reader :: proc(sr: ^strings.Reader, content: string, buf: []u8) -> bufio.Reader {
	reader: bufio.Reader
	bufio.reader_init_with_buf(&reader, strings.to_reader(sr, content), buf)
	return reader
}

@(test)
empty_and_whitespace_lines_are_skipped :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	content := "\n   \t\r\n{\"a\":1}\r\n\n"
	sr: strings.Reader
	buf: [128]u8
	reader := _make_reader(&sr, content, buf[:])
	defer bufio.reader_destroy(&reader)

	data, status := read_message_bounded(&reader, context.temp_allocator, 1024)
	testing.expect_value(t, status, Read_Status.Empty)

	data, status = read_message_bounded(&reader, context.temp_allocator, 1024)
	testing.expect_value(t, status, Read_Status.Empty)

	data, status = read_message_bounded(&reader, context.temp_allocator, 1024)
	testing.expect_value(t, status, Read_Status.Ok)
	testing.expect_value(t, string(data), `{"a":1}`)

	data, status = read_message_bounded(&reader, context.temp_allocator, 1024)
	testing.expect_value(t, status, Read_Status.Empty)

	_, status = read_message_bounded(&reader, context.temp_allocator, 1024)
	testing.expect_value(t, status, Read_Status.Eof)
}

@(test)
oversized_line_is_discarded_and_stream_continues :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	content := "0123456789\n{\"ok\":true}\n"
	sr: strings.Reader
	buf: [8]u8
	reader := _make_reader(&sr, content, buf[:])
	defer bufio.reader_destroy(&reader)

	_, status := read_message_bounded(&reader, context.temp_allocator, 5)
	testing.expect_value(t, status, Read_Status.Too_Large)

	data, ok_status := read_message_bounded(&reader, context.temp_allocator, 64)
	testing.expect_value(t, ok_status, Read_Status.Ok)
	testing.expect_value(t, string(data), `{"ok":true}`)
}

@(test)
line_exactly_at_limit_is_accepted :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	content := "12345\n"
	sr: strings.Reader
	buf: [64]u8
	reader := _make_reader(&sr, content, buf[:])
	defer bufio.reader_destroy(&reader)

	data, status := read_message_bounded(&reader, context.temp_allocator, 5)
	testing.expect_value(t, status, Read_Status.Ok)
	testing.expect_value(t, string(data), "12345")
}
