package mcp

import "core:strings"
import "core:testing"

@(test)
stdio_split_messages_classify_requests_notifications_and_cancellation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	request_payload := `{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"work","arguments":{}}}`
	request := _stdio_message_from_bytes(transmute([]u8)request_payload)
	testing.expect_value(t, request.kind, Stdio_Message_Kind.Request)
	testing.expect_value(t, request.method, "tools/call")
	testing.expect(t, request_id_equal(request.id, i64(7)))
	testing.expect_value(t, string(request.raw), request_payload)
	testing.expect(t, !request.has_cancellation_id)

	notification_payload := `{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}`
	notification := _stdio_message_from_bytes(transmute([]u8)notification_payload)
	testing.expect_value(t, notification.kind, Stdio_Message_Kind.Notification)
	testing.expect(t, notification.id == nil)

	cancellation_payload := `{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}},"requestId":"request-7"}}`
	cancellation := _stdio_message_from_bytes(transmute([]u8)cancellation_payload)
	testing.expect_value(t, cancellation.kind, Stdio_Message_Kind.Cancellation)
	testing.expect(t, cancellation.has_cancellation_id)
	testing.expect(t, request_id_equal(cancellation.cancellation_id, string("request-7")))
	parsed_id, parsed_ok := cancellation_request_id(transmute([]u8)cancellation_payload, context.temp_allocator)
	testing.expect(t, parsed_ok)
	testing.expect(t, request_id_equal(parsed_id, string("request-7")))
	_, not_cancellation := cancellation_request_id(transmute([]u8)request_payload, context.temp_allocator)
	testing.expect(t, !not_cancellation)

	missing_payload := `{"jsonrpc":"2.0","method":"notifications/cancelled","params":{}}`
	missing_target := _stdio_message_from_bytes(transmute([]u8)missing_payload)
	testing.expect_value(t, missing_target.kind, Stdio_Message_Kind.Cancellation)
	testing.expect(t, !missing_target.has_cancellation_id)

	invalid_payload := `{"jsonrpc":`
	invalid := _stdio_message_from_bytes(transmute([]u8)invalid_payload)
	testing.expect_value(t, invalid.kind, Stdio_Message_Kind.Invalid)
	testing.expect(t, strings.contains(string(invalid.raw), "jsonrpc"))
}
