package mcp

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:testing"

@(private)
MODERN_META :: `"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"test-client","version":"1.0"},"io.modelcontextprotocol/clientCapabilities":{}}`

@(private)
_modern_payload :: proc(id: string, method: string, extra_params: string = "") -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
	strings.write_string(&b, id)
	strings.write_string(&b, `,"method":"`)
	strings.write_string(&b, method)
	strings.write_string(&b, `","params":{`)
	strings.write_string(&b, MODERN_META)
	strings.write_string(&b, extra_params)
	strings.write_string(&b, `}}`)
	return strings.to_string(b)
}

@(private)
_dispatch_payload :: proc(t: ^testing.T, s: ^MCPServer, payload: string) -> string {
	value, parse_err := json.parse_string(payload, allocator = context.temp_allocator)
	testing.expect_value(t, parse_err, nil)
	req, ok := _extract_request(value)
	testing.expect(t, ok, "request must parse")
	resp, has_resp := _dispatch(s, req)
	testing.expect(t, has_resp, "request must produce a response")
	return resp
}

@(private)
_expect_fragments :: proc(t: ^testing.T, payload: string, fragments: []string) {
	for fragment in fragments {
		testing.expect(t, strings.contains(payload, fragment), fragment)
	}
}

@(private)
_test_tool :: proc(params: json.Value, allocator: runtime.Allocator) -> Tool_Result {
	return tool_ok("ok", allocator)
}

@(test)
modern_discover_returns_identity_capabilities_and_cache_hints :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: MCPServer
	server_init(&s, "test-server", "1.0.0")
	defer delete(s.tools)
	defer delete(s.resources)
	defer delete(s.prompts)
	s.title = "Test Server"
	s.instructions = "Use the test tools."

	resp := _dispatch_payload(t, &s, _modern_payload(`"discover-1"`, "server/discover"))
	_expect_fragments(t, resp, []string{
		`"resultType":"complete"`,
		`"supportedVersions":["2026-07-28","2025-11-25"]`,
		`"capabilities":{"tools":{}}`,
		`"io.modelcontextprotocol/serverInfo":{"name":"test-server","title":"Test Server","version":"1.0.0"}`,
		`"instructions":"Use the test tools."`,
		`"ttlMs":0`,
		`"cacheScope":"private"`,
	})
}

@(test)
modern_cache_hints_are_host_configurable :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: MCPServer
	server_init(&s, "test-server", "1.0.0")
	defer delete(s.tools)
	defer delete(s.resources)
	defer delete(s.prompts)
	s.cache_ttl_ms = 2500
	s.cache_scope = .Public

	resp := _dispatch_payload(t, &s, _modern_payload("1", "tools/list"))
	_expect_fragments(t, resp, []string{`"ttlMs":2500`, `"cacheScope":"public"`})
}

@(test)
modern_tool_call_has_result_type_without_cache_hints :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: MCPServer
	server_init(&s, "test-server", "1.0.0")
	defer delete(s.tools)
	defer delete(s.resources)
	defer delete(s.prompts)
	server_register_tool(&s, Tool{
		defn = ToolDefinition{name = "test", description = "Test tool", input_schema = `{"type":"object"}`},
		simple_handler = _test_tool,
	})

	modern := _dispatch_payload(t, &s, _modern_payload("1", "tools/call", `,"name":"test","arguments":{}`))
	_expect_fragments(t, modern, []string{`"resultType":"complete"`, `"isError":false`})
	testing.expect(t, !strings.contains(modern, `"ttlMs"`), "tool calls are not cacheable")
	testing.expect(t, !strings.contains(modern, `"cacheScope"`), "tool calls are not cacheable")

	legacy := _dispatch_payload(t, &s, `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"test","arguments":{}}}`)
	testing.expect(t, !strings.contains(legacy, `"resultType"`), "legacy wire format must not gain resultType")
	testing.expect(t, !strings.contains(legacy, `"ttlMs"`), "legacy wire format must not gain cache hints")
}

@(test)
legacy_extension_meta_does_not_select_modern_era :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: MCPServer
	server_init(&s, "test-server", "1.0.0")
	defer delete(s.tools)
	defer delete(s.resources)
	defer delete(s.prompts)

	resp := _dispatch_payload(t, &s, `{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"progressToken":"progress-1"}}}`)
	_expect_fragments(t, resp, []string{`"tools":[]`})
	testing.expect(t, !strings.contains(resp, `"resultType"`), "legacy extension metadata must retain legacy semantics")
	testing.expect(t, !strings.contains(resp, `"cacheScope"`), "legacy extension metadata must retain legacy semantics")
}

@(test)
malformed_modern_metadata_is_invalid_params :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: MCPServer
	server_init(&s, "test-server", "1.0.0")
	defer delete(s.tools)
	defer delete(s.resources)
	defer delete(s.prompts)

	payloads := []string{
		`{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{}}}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}`,
		`{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/clientCapabilities":{}}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":7,"io.modelcontextprotocol/clientCapabilities":{}}}}`,
		`{"jsonrpc":"2.0","id":5,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"client"}}}}`,
		`{"jsonrpc":"2.0","id":6,"method":"tools/list","params":{"_meta":[]}}`,
	}
	for payload in payloads {
		resp := _dispatch_payload(t, &s, payload)
		_expect_fragments(t, resp, []string{`"code":-32602`})
		testing.expect(t, !strings.contains(resp, `"code":-32022`), "malformed metadata is not a version mismatch")
	}
}

@(test)
unsupported_modern_version_returns_structured_error :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: MCPServer
	server_init(&s, "test-server", "1.0.0")
	defer delete(s.tools)
	defer delete(s.resources)
	defer delete(s.prompts)

	resp := _dispatch_payload(t, &s, `{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"1900-01-01","io.modelcontextprotocol/clientCapabilities":{}}}}`)
	_expect_fragments(t, resp, []string{
		`"code":-32022`,
		`"message":"Unsupported protocol version"`,
		`"supported":["2026-07-28","2025-11-25"]`,
		`"requested":"1900-01-01"`,
	})
}

@(test)
supported_version_list_is_per_server :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: MCPServer
	server_init(&s, "test-server", "1.0.0")
	defer delete(s.tools)
	defer delete(s.resources)
	defer delete(s.prompts)
	s.supported_versions = []string{MCP_PROTOCOL_VERSION_LEGACY}

	resp := _dispatch_payload(t, &s, _modern_payload("1", "tools/list"))
	_expect_fragments(t, resp, []string{`"code":-32022`, `"supported":["2025-11-25"]`, `"requested":"2026-07-28"`})
}

@(test)
discovery_then_legacy_initialize_does_not_make_era_sticky :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: MCPServer
	server_init(&s, "test-server", "1.0.0")
	defer delete(s.tools)
	defer delete(s.resources)
	defer delete(s.prompts)

	discover := _dispatch_payload(t, &s, _modern_payload("1", "server/discover"))
	testing.expect(t, strings.contains(discover, `"resultType":"complete"`))

	legacy_initialize := _dispatch_payload(t, &s, `{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}`)
	_expect_fragments(t, legacy_initialize, []string{`"protocolVersion":"2025-11-25"`})
	testing.expect(t, !strings.contains(legacy_initialize, `"resultType"`))

	modern_list := _dispatch_payload(t, &s, _modern_payload("3", "tools/list"))
	testing.expect(t, strings.contains(modern_list, `"resultType":"complete"`))
	legacy_list := _dispatch_payload(t, &s, `{"jsonrpc":"2.0","id":4,"method":"tools/list","params":{}}`)
	testing.expect(t, !strings.contains(legacy_list, `"resultType"`))
}

@(test)
modern_ping_is_removed_but_legacy_ping_remains :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: MCPServer
	server_init(&s, "test-server", "1.0.0")
	defer delete(s.tools)
	defer delete(s.resources)
	defer delete(s.prompts)

	modern := _dispatch_payload(t, &s, _modern_payload("1", "ping"))
	_expect_fragments(t, modern, []string{`"code":-32601`})
	legacy := _dispatch_payload(t, &s, `{"jsonrpc":"2.0","id":2,"method":"ping","params":{}}`)
	_expect_fragments(t, legacy, []string{`"result":{}`})
}

@(private)
_test_resource :: proc(uri: string, allocator: runtime.Allocator) -> Resource_Result {
	return resource_ok("resource-text", "text/plain")
}

@(private)
_test_prompt :: proc(args: map[string]string, allocator: runtime.Allocator) -> []Prompt_Message {
	messages := make([]Prompt_Message, 1, allocator)
	messages[0] = Prompt_Message{role = "user", content = "hello"}
	return messages
}

@(test)
resource_and_prompt_results_use_their_modern_cache_policy :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	s: MCPServer
	server_init(&s, "test-server", "1.0.0")
	defer delete(s.tools)
	defer delete(s.resources)
	defer delete(s.prompts)
	server_register_resource(&s, Resource_Def{
		uri = "test://resource",
		name = "Test resource",
		simple_handler = _test_resource,
	})
	server_register_prompt(&s, Prompt_Def{
		name = "test-prompt",
		simple_handler = _test_prompt,
	})

	modern_read := _dispatch_payload(t, &s, _modern_payload("1", "resources/read", `,"uri":"test://resource"`))
	_expect_fragments(t, modern_read, []string{`"resultType":"complete"`, `"ttlMs":0`, `"cacheScope":"private"`, `"text":"resource-text"`})

	modern_prompt := _dispatch_payload(t, &s, _modern_payload("2", "prompts/get", `,"name":"test-prompt","arguments":{}`))
	_expect_fragments(t, modern_prompt, []string{`"resultType":"complete"`, `"messages":[`})
	testing.expect(t, !strings.contains(modern_prompt, `"ttlMs"`), "prompt gets are not cacheable")
	testing.expect(t, !strings.contains(modern_prompt, `"cacheScope"`), "prompt gets are not cacheable")

	legacy_read := _dispatch_payload(t, &s, `{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"test://resource"}}`)
	testing.expect(t, !strings.contains(legacy_read, `"resultType"`), "legacy resource reads must retain their wire format")
	testing.expect(t, !strings.contains(legacy_read, `"cacheScope"`), "legacy resource reads must retain their wire format")
}
