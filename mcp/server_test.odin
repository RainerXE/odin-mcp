package mcp

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(test)
fractional_request_id_is_preserved :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	val, err := json.parse_string(`{"jsonrpc":"2.0","id":3.7,"method":"ping"}`, allocator = context.temp_allocator)
	testing.expect_value(t, err, nil)

	req, ok := _extract_request(val)
	testing.expect(t, ok, "request must parse")
	id, is_float := req.id.(f64)
	testing.expect(t, is_float, "fractional id must stay a float")
	testing.expect_value(t, id, 3.7)

	resp := build_success_response(req.id, `{}`, context.temp_allocator)
	testing.expect(t, strings.contains(resp, `"id":3.7`), "response must echo 3.7, not a truncated integer")
}

@(test)
legacy_initialize_still_works :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: MCPServer
	server_init(&s, "test-server", "1.0.0")
	defer delete(s.tools)
	defer delete(s.resources)
	defer delete(s.prompts)

	resp, has_resp := _dispatch(&s, MCPRequest{id = i64(1), method = "initialize"})
	testing.expect(t, has_resp)
	testing.expect(t, strings.contains(resp, `"protocolVersion":"2025-11-25"`))
	testing.expect(t, strings.contains(resp, `"name":"test-server"`))

	_, has_resp = _dispatch(&s, MCPRequest{method = "notifications/initialized"})
	testing.expect(t, !has_resp)
}

@(test)
unknown_method_returns_method_not_found :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: MCPServer
	server_init(&s, "test-server", "1.0.0")
	defer delete(s.tools)
	defer delete(s.resources)
	defer delete(s.prompts)

	resp, has_resp := _dispatch(&s, MCPRequest{id = i64(1), method = "does/not/exist"})
	testing.expect(t, has_resp)
	testing.expect(t, strings.contains(resp, `"code":-32601`))
}
