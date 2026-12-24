// json_helpers.odin — JSON building helpers for MCP requests and responses.
package mcp

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

// json_escape_string writes s as a JSON-quoted, escaped string into b.
json_escape_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for c in s {
		switch c {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\b': strings.write_string(b, `\b`)
		case '\f': strings.write_string(b, `\f`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case '\t': strings.write_string(b, `\t`)
		case:
			if c < 0x20 {
				hex := "0123456789abcdef"
				strings.write_string(b, `\u00`)
				strings.write_byte(b, hex[(c >> 4) & 0xf])
				strings.write_byte(b, hex[c & 0xf])
			} else {
				strings.write_rune(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

// json_compact_fragment validates and compacts a JSON fragment with the
// caller's allocator. The returned string is owned by that allocator.
json_compact_fragment :: proc(fragment: string, allocator: runtime.Allocator) -> (compact: string, ok: bool) {
	value, parse_err := json.parse_string(fragment, parse_integers = true, allocator = allocator)
	if parse_err != nil {
		return "", false
	}

	encoded, marshal_err := json.marshal(value, allocator = allocator)
	if marshal_err != nil {
		return "", false
	}
	return string(encoded), true
}

// json_write_compact_fragment validates a pre-serialized JSON fragment and
// writes its compact representation into b. MCP stdio messages are delimited
// by newlines and therefore cannot contain pretty-printing line breaks.
json_write_compact_fragment :: proc(b: ^strings.Builder, fragment: string) -> bool {
	compact, ok := json_compact_fragment(fragment, context.temp_allocator)
	if !ok {
		return false
	}
	strings.write_string(b, compact)
	return true
}

// rpcid_to_json writes the JSON representation of id into b.
// Absent id (zero union) → "null".
rpcid_to_json :: proc(b: ^strings.Builder, id: RPCID) {
	switch v in id {
	case i64:    fmt.sbprint(b, v)
	case f64:    fmt.sbprint(b, v)
	case string: json_escape_string(b, v)
	case:        strings.write_string(b, "null")
	}
}

// build_success_response wraps a pre-serialised result JSON fragment in a
// JSON-RPC 2.0 success envelope.
build_success_response :: proc(id: RPCID, result: string, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
	rpcid_to_json(&b, id)
	strings.write_string(&b, `,"result":`)
	strings.write_string(&b, result)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// build_error_response builds a JSON-RPC 2.0 error envelope.
build_error_response :: proc(id: RPCID, code: int, message: string, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
	rpcid_to_json(&b, id)
	strings.write_string(&b, `,"error":{"code":`)
	fmt.sbprint(&b, code)
	strings.write_string(&b, `,"message":`)
	json_escape_string(&b, message)
	strings.write_string(&b, `}}`)
	return strings.to_string(b)
}

// build_error_response_with_data builds a JSON-RPC 2.0 error envelope with a
// pre-serialized JSON data fragment.
build_error_response_with_data :: proc(id: RPCID, code: int, message: string, data: string, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"jsonrpc":"2.0","id":`)
	rpcid_to_json(&b, id)
	strings.write_string(&b, `,"error":{"code":`)
	fmt.sbprint(&b, code)
	strings.write_string(&b, `,"message":`)
	json_escape_string(&b, message)
	strings.write_string(&b, `,"data":`)
	strings.write_string(&b, data)
	strings.write_string(&b, `}}`)
	return strings.to_string(b)
}

@(private)
_write_field_prefix :: proc(b: ^strings.Builder, first: ^bool, name: string) {
	if !first^ { strings.write_byte(b, ',') }
	json_escape_string(b, name)
	strings.write_byte(b, ':')
	first^ = false
}

@(private)
_write_meta :: proc(b: ^strings.Builder, fragment: string) {
	if fragment == "" { return }
	strings.write_string(b, `,"_meta":`)
	if !json_write_compact_fragment(b, fragment) {
		strings.write_string(b, `{}`)
	}
}

@(private)
_content_annotations_empty :: proc(annotations: Content_Annotations) -> bool {
	return len(annotations.audience) == 0 && !annotations.priority.set && annotations.last_modified == ""
}

@(private)
_write_content_annotations :: proc(b: ^strings.Builder, annotations: Content_Annotations) {
	if _content_annotations_empty(annotations) { return }
	strings.write_string(b, `,"annotations":{`)
	first := true
	if len(annotations.audience) > 0 {
		_write_field_prefix(b, &first, "audience")
		strings.write_byte(b, '[')
		for role, i in annotations.audience {
			if i > 0 { strings.write_byte(b, ',') }
			json_escape_string(b, role)
		}
		strings.write_byte(b, ']')
	}
	if annotations.priority.set {
		_write_field_prefix(b, &first, "priority")
		fmt.sbprint(b, annotations.priority.value)
	}
	if annotations.last_modified != "" {
		_write_field_prefix(b, &first, "lastModified")
		json_escape_string(b, annotations.last_modified)
	}
	strings.write_byte(b, '}')
}

@(private)
_tool_annotations_empty :: proc(annotations: Tool_Annotations) -> bool {
	return annotations.title == "" && !annotations.read_only.set && !annotations.destructive.set &&
		!annotations.idempotent.set && !annotations.open_world.set
}

@(private)
_write_optional_bool :: proc(b: ^strings.Builder, first: ^bool, name: string, value: Optional_Bool) {
	if !value.set { return }
	_write_field_prefix(b, first, name)
	strings.write_string(b, "true" if value.value else "false")
}

@(private)
_write_tool_annotations :: proc(b: ^strings.Builder, annotations: Tool_Annotations) {
	if _tool_annotations_empty(annotations) { return }
	strings.write_string(b, `,"annotations":{`)
	first := true
	if annotations.title != "" {
		_write_field_prefix(b, &first, "title")
		json_escape_string(b, annotations.title)
	}
	_write_optional_bool(b, &first, "readOnlyHint", annotations.read_only)
	_write_optional_bool(b, &first, "destructiveHint", annotations.destructive)
	_write_optional_bool(b, &first, "idempotentHint", annotations.idempotent)
	_write_optional_bool(b, &first, "openWorldHint", annotations.open_world)
	strings.write_byte(b, '}')
}

@(private)
_write_tool_definition :: proc(b: ^strings.Builder, defn: ToolDefinition) {
	strings.write_string(b, `{"name":`)
	json_escape_string(b, defn.name)
	if defn.title != "" {
		strings.write_string(b, `,"title":`)
		json_escape_string(b, defn.title)
	}
	strings.write_string(b, `,"description":`)
	json_escape_string(b, defn.description)
	strings.write_string(b, `,"inputSchema":`)
	if !json_write_compact_fragment(b, defn.input_schema) {
		strings.write_string(b, `{}`)
	}
	if defn.output_schema != "" {
		strings.write_string(b, `,"outputSchema":`)
		if !json_write_compact_fragment(b, defn.output_schema) {
			strings.write_string(b, `{}`)
		}
	}
	_write_tool_annotations(b, defn.annotations)
	_write_meta(b, defn.meta)
	strings.write_byte(b, '}')
}

@(private)
_write_resource_definition :: proc(b: ^strings.Builder, res: Resource_Def) {
	strings.write_string(b, `{"uri":`)
	json_escape_string(b, res.uri)
	strings.write_string(b, `,"name":`)
	json_escape_string(b, res.name)
	if res.title != "" {
		strings.write_string(b, `,"title":`)
		json_escape_string(b, res.title)
	}
	if res.description != "" {
		strings.write_string(b, `,"description":`)
		json_escape_string(b, res.description)
	}
	if res.mime_type != "" {
		strings.write_string(b, `,"mimeType":`)
		json_escape_string(b, res.mime_type)
	}
	if res.size.set {
		strings.write_string(b, `,"size":`)
		fmt.sbprint(b, res.size.value)
	}
	_write_content_annotations(b, res.annotations)
	_write_meta(b, res.meta)
	strings.write_byte(b, '}')
}

@(private)
_write_tool_content :: proc(b: ^strings.Builder, item: Tool_Content) {
	switch item.kind {
	case .Text:
		strings.write_string(b, `{"type":"text","text":`)
		json_escape_string(b, item.text)
	case .Image:
		strings.write_string(b, `{"type":"image","data":`)
		json_escape_string(b, item.data)
		strings.write_string(b, `,"mimeType":`)
		json_escape_string(b, item.mime_type)
	case .Audio:
		strings.write_string(b, `{"type":"audio","data":`)
		json_escape_string(b, item.data)
		strings.write_string(b, `,"mimeType":`)
		json_escape_string(b, item.mime_type)
	case .Resource_Link:
		strings.write_string(b, `{"type":"resource_link","uri":`)
		json_escape_string(b, item.uri)
		strings.write_string(b, `,"name":`)
		json_escape_string(b, item.name)
		if item.title != "" {
			strings.write_string(b, `,"title":`)
			json_escape_string(b, item.title)
		}
		if item.description != "" {
			strings.write_string(b, `,"description":`)
			json_escape_string(b, item.description)
		}
		if item.mime_type != "" {
			strings.write_string(b, `,"mimeType":`)
			json_escape_string(b, item.mime_type)
		}
		if item.size.set {
			strings.write_string(b, `,"size":`)
			fmt.sbprint(b, item.size.value)
		}
	case .Embedded_Resource:
		strings.write_string(b, `{"type":"resource","resource":{"uri":`)
		json_escape_string(b, item.uri)
		if item.mime_type != "" {
			strings.write_string(b, `,"mimeType":`)
			json_escape_string(b, item.mime_type)
		}
		if item.resource_kind == .Blob {
			strings.write_string(b, `,"blob":`)
			json_escape_string(b, item.blob)
		} else {
			strings.write_string(b, `,"text":`)
			json_escape_string(b, item.text)
		}
		strings.write_byte(b, '}')
	}
	_write_content_annotations(b, item.annotations)
	_write_meta(b, item.meta)
	strings.write_byte(b, '}')
}

@(private)
_tool_result_fragment :: proc(result: Tool_Result, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"content":[`)
	for item, i in result.content {
		if i > 0 { strings.write_byte(&b, ',') }
		_write_tool_content(&b, item)
	}
	strings.write_byte(&b, ']')
	if result.structured_content != "" {
		strings.write_string(&b, `,"structuredContent":`)
		if !json_write_compact_fragment(&b, result.structured_content) {
			strings.write_string(&b, `null`)
		}
	}
	strings.write_string(&b, `,"isError":`)
	strings.write_string(&b, "true" if result.is_error else "false")
	_write_meta(&b, result.meta)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// build_tool_result_from builds a MCP CallToolResult JSON-RPC response from a Tool_Result.
build_tool_result_from :: proc(id: RPCID, result: Tool_Result, allocator: runtime.Allocator) -> string {
	return build_success_response(id, _tool_result_fragment(result, allocator), allocator)
}
