package mcp

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:testing"

@(private)
_STRUCTURED_INPUT_SCHEMA :: `{"type":"object","required":["file"],"properties":{"file":{"type":"string"}},"additionalProperties":false}`

@(private)
_STRUCTURED_OUTPUT_SCHEMA :: `{
	"type":"object",
	"required":["errors","warnings","diagnostics"],
	"properties":{
		"errors":{"type":"integer"},
		"warnings":{"type":"integer"},
		"diagnostics":{
			"type":"array",
			"items":{
				"type":"object",
				"required":["file","line","severity","message"],
				"properties":{
					"file":{"type":"string"},
					"line":{"type":"integer"},
					"severity":{"type":"string","enum":["error","warning"]},
					"message":{"type":"string"}
				},
				"additionalProperties":false
			}
		}
	},
	"additionalProperties":false
}`

@(private)
_SIMPLE_OUTPUT_SCHEMA :: `{"type":"object","required":["errors"],"properties":{"errors":{"type":"integer"}},"additionalProperties":false}`

@(private)
_Structured_State :: struct {
	calls: int,
}

@(private)
_structured_handler :: proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result {
	state := cast(^_Structured_State)ctx.tool_user_data
	state.calls += 1
	result, ok := tool_ok_structured(`{"errors":2,"warnings":4,"diagnostics":[{"file":"renderer.odin","line":127,"severity":"error","message":"Type mismatch"}]}`, ctx.allocator)
	if !ok { return tool_error(.Internal, "invalid structured result", ctx.allocator) }
	return result
}

@(private)
_structured_dispatch :: proc(t: ^testing.T, s: ^Server, payload: string) -> string {
	ctx := Request_Context{allocator = context.temp_allocator}
	response, status := dispatch(s, transmute([]u8)payload, &ctx)
	testing.expect_value(t, status, Dispatch_Status.Ok)
	return response
}

@(private)
_init_structured_server :: proc(t: ^testing.T, s: ^Server, state: ^_Structured_State, validate: bool) {
	testing.expect_value(t, init(s, Server_Config{name = "structured", version = "1", validate_input = validate}, context.allocator), Init_Error.None)
	testing.expect_value(t, register_tool(s, Tool{
		defn = ToolDefinition{
			name = "analyse",
			title = "Analyse Odin source",
			description = "Return diagnostics",
			input_schema = _STRUCTURED_INPUT_SCHEMA,
			output_schema = _STRUCTURED_OUTPUT_SCHEMA,
			annotations = Tool_Annotations{
				title = "Odin analysis",
				read_only = Optional_Bool{set = true, value = true},
				destructive = Optional_Bool{set = true, value = false},
				open_world = Optional_Bool{set = true, value = false},
			},
		},
		request_handler = _structured_handler,
		user_data = state,
	}), Registration_Error.None)
}

@(test)
structured_tool_list_and_call_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Server
	state: _Structured_State
	_init_structured_server(t, &s, &state, true)
	defer destroy(&s)

	list := _structured_dispatch(t, &s, _modern_payload("1", "tools/list"))
	_expect_fragments(t, list, []string{
		`"title":"Analyse Odin source"`,
		`"outputSchema":{`,
		`"readOnlyHint":true`,
		`"destructiveHint":false`,
		`"openWorldHint":false`,
		`"title":"Odin analysis"`,
	})
	testing.expect(t, !strings.contains(list, "idempotentHint"), "omitted annotations must stay omitted")

	modern := _structured_dispatch(t, &s, _modern_payload("2", "tools/call", `,"name":"analyse","arguments":{"file":"renderer.odin"}`))
	_expect_fragments(t, modern, []string{
		`"resultType":"complete"`,
		`"structuredContent":{`,
		`"errors":2`,
		`"warnings":4`,
		`"file":"renderer.odin"`,
		`"line":127`,
		`"isError":false`,
		`"type":"text"`,
	})
	testing.expect_value(t, state.calls, 1)

	legacy_payload := `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"analyse","arguments":{"file":"renderer.odin"}}}`
	legacy := _structured_dispatch(t, &s, legacy_payload)
	testing.expect(t, strings.contains(legacy, `"structuredContent":{`))
	testing.expect(t, !strings.contains(legacy, `"resultType"`))
	testing.expect_value(t, state.calls, 2)
}

@(test)
input_validation_prevents_handler_and_returns_field_path :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Server
	state: _Structured_State
	_init_structured_server(t, &s, &state, true)
	defer destroy(&s)

	response := _structured_dispatch(t, &s, _modern_payload("1", "tools/call", `,"name":"analyse","arguments":{}`))
	_expect_fragments(t, response, []string{
		`"isError":true`,
		`"kind":"invalid_params"`,
		`"taxonomy":"validation"`,
		`"path":"$.file"`,
		`"message":"required property is missing"`,
	})
	testing.expect_value(t, state.calls, 0)
}

@(private)
_bad_output_handler :: proc(params: json.Value, allocator: runtime.Allocator) -> Tool_Result {
	result, _ := tool_ok_structured(`{"errors":"two"}`, allocator)
	return result
}

@(private)
_missing_output_handler :: proc(params: json.Value, allocator: runtime.Allocator) -> Tool_Result {
	return tool_ok("missing", allocator)
}

@(private)
_invalid_output_handler :: proc(params: json.Value, allocator: runtime.Allocator) -> Tool_Result {
	return Tool_Result{structured_content = "{"}
}

@(private)
_fallback_output_handler :: proc(params: json.Value, allocator: runtime.Allocator) -> Tool_Result {
	return Tool_Result{structured_content = `{"errors":2}`}
}

@(private)
_register_output_tool :: proc(t: ^testing.T, s: ^Server, name: string, handler: Simple_Tool_Handler) {
	testing.expect_value(t, register_tool(s, Tool{
		defn = ToolDefinition{name = name, input_schema = `{"type":"object"}`, output_schema = _SIMPLE_OUTPUT_SCHEMA},
		simple_handler = handler,
	}), Registration_Error.None)
}

@(test)
output_schema_failures_are_typed_and_text_fallback_is_added :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "outputs", version = "1"}, context.allocator), Init_Error.None)
	defer destroy(&s)
	_register_output_tool(t, &s, "bad", _bad_output_handler)
	_register_output_tool(t, &s, "missing", _missing_output_handler)
	_register_output_tool(t, &s, "invalid", _invalid_output_handler)
	_register_output_tool(t, &s, "fallback", _fallback_output_handler)

	bad := _structured_dispatch(t, &s, _modern_payload("1", "tools/call", `,"name":"bad","arguments":{}`))
	_expect_fragments(t, bad, []string{`"isError":true`, `"taxonomy":"internal"`, `"path":"$.errors"`})

	missing := _structured_dispatch(t, &s, _modern_payload("2", "tools/call", `,"name":"missing","arguments":{}`))
	_expect_fragments(t, missing, []string{`"isError":true`, `"message":"outputSchema requires structuredContent"`})

	invalid := _structured_dispatch(t, &s, _modern_payload("3", "tools/call", `,"name":"invalid","arguments":{}`))
	_expect_fragments(t, invalid, []string{`"isError":true`, `"message":"structuredContent must be valid JSON"`})
	testing.expect(t, !strings.contains(invalid, `"structuredContent":null`))

	fallback := _structured_dispatch(t, &s, _modern_payload("4", "tools/call", `,"name":"fallback","arguments":{}`))
	_expect_fragments(t, fallback, []string{`"isError":false`, `"structuredContent":{`, `"errors":2`, `"type":"text"`})
}

@(private)
_content_handler :: proc(params: json.Value, allocator: runtime.Allocator) -> Tool_Result {
	content := make([]Tool_Content, 6, allocator)
	content[0] = text_content("hello")
	content[1] = image_content("aW1hZ2U=", "image/png")
	content[2] = audio_content("YXVkaW8=", "audio/wav")
	link := resource_link("test://link", "Linked resource")
	link.title = "Link title"
	link.description = "Link description"
	link.mime_type = "text/plain"
	link.size = Optional_Int{set = true, value = 0}
	audience := make([]string, 2, allocator)
	audience[0] = "user"
	audience[1] = "assistant"
	link.annotations = Content_Annotations{
		audience = audience,
		priority = Optional_Number{set = true, value = 0.25},
		last_modified = "2026-01-02T03:04:05Z",
	}
	link.meta = `{"source":"content"}`
	content[3] = link
	content[4] = embedded_text_resource("test://text", "embedded text", "text/plain")
	content[5] = embedded_blob_resource("test://blob", "AAEC", "application/octet-stream")
	return tool_ok_content(content)
}

@(test)
content_blocks_serialize_standard_shapes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "content", version = "1"}, context.allocator), Init_Error.None)
	defer destroy(&s)
	testing.expect_value(t, register_tool(&s, Tool{
		defn = ToolDefinition{name = "content", input_schema = `{"type":"object"}`},
		simple_handler = _content_handler,
	}), Registration_Error.None)

	response := _structured_dispatch(t, &s, _modern_payload("1", "tools/call", `,"name":"content","arguments":{}`))
	_expect_fragments(t, response, []string{
		`"type":"text","text":"hello"`,
		`"type":"image","data":"aW1hZ2U=","mimeType":"image/png"`,
		`"type":"audio","data":"YXVkaW8=","mimeType":"audio/wav"`,
		`"type":"resource_link","uri":"test://link","name":"Linked resource"`,
		`"title":"Link title"`,
		`"size":0`,
		`"audience":["user","assistant"]`,
		`"priority":0.25`,
		`"lastModified":"2026-01-02T03:04:05Z"`,
		`"_meta":{"source":"content"}`,
		`"type":"resource","resource":{"uri":"test://text","mimeType":"text/plain","text":"embedded text"}`,
		`"type":"resource","resource":{"uri":"test://blob","mimeType":"application/octet-stream","blob":"AAEC"}`,
	})
}

@(private)
_blob_resource_handler :: proc(uri: string, allocator: runtime.Allocator) -> Resource_Result {
	result := resource_ok_blob("AAE=", "application/octet-stream")
	result.meta = `{"source":"resource"}`
	return result
}

@(test)
resource_annotations_blobs_and_modern_not_found_errors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Server
	testing.expect_value(t, init(&s, Server_Config{name = "resources", version = "1"}, context.allocator), Init_Error.None)
	defer destroy(&s)
	testing.expect_value(t, register_resource(&s, Resource_Def{
		uri = "test://blob",
		name = "Blob",
		title = "Blob title",
		mime_type = "application/octet-stream",
		size = Optional_Int{set = true, value = 0},
		annotations = Content_Annotations{priority = Optional_Number{set = true, value = 0.5}},
		meta = `{"kind":"blob"}`,
		simple_handler = _blob_resource_handler,
	}), Registration_Error.None)

	list := _structured_dispatch(t, &s, _modern_payload("1", "resources/list"))
	_expect_fragments(t, list, []string{`"title":"Blob title"`, `"size":0`, `"priority":0.5`, `"_meta":{"kind":"blob"}`})
	read := _structured_dispatch(t, &s, _modern_payload("2", "resources/read", `,"uri":"test://blob"`))
	_expect_fragments(t, read, []string{`"blob":"AAE="`, `"_meta":{"source":"resource"}`})
	testing.expect(t, !strings.contains(read, `"text":`))

	modern_missing := _structured_dispatch(t, &s, _modern_payload("3", "resources/read", `,"uri":"test://missing"`))
	testing.expect(t, strings.contains(modern_missing, `"code":-32602`))
	legacy_payload := `{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"test://missing"}}`
	legacy_missing := _structured_dispatch(t, &s, legacy_payload)
	testing.expect(t, strings.contains(legacy_missing, `"code":-32601`))
}
