// tool_validation.odin — Tool input/output validation across the dispatch seam.
package mcp

import "base:runtime"
import "core:encoding/json"

@(private)
_validate_tool_input :: proc(s: ^MCPServer, tool: Tool, arguments: json.Value, allocator: runtime.Allocator) -> (Tool_Result, bool) {
	if !s.validate_input { return Tool_Result{}, false }
	validation := validate_json_fragment(tool.defn.input_schema, arguments, allocator)
	if validation.valid { return Tool_Result{}, false }
	return tool_error_detail(.Invalid_Params, .Validation, validation.message, validation.path, allocator), true
}

@(private)
_ensure_structured_text :: proc(result: ^Tool_Result, allocator: runtime.Allocator) {
	for item in result.content {
		if item.kind == .Text { return }
	}
	previous := result.content
	content := make([]Tool_Content, len(previous) + 1, allocator)
	copy(content[:len(previous)], previous)
	content[len(previous)] = text_content(result.structured_content)
	result.content = content
}

// _validate_structured_result validates JSON syntax for every structured
// result and enforces outputSchema for successful calls. It also guarantees a
// text serialization when an output schema is present.
@(private)
_validate_structured_result :: proc(tool: Tool, result: Tool_Result, allocator: runtime.Allocator) -> Tool_Result {
	adjusted := result
	if adjusted.kind != .Complete { return adjusted }
	if adjusted.structured_content == "" {
		if tool.defn.output_schema != "" && !adjusted.is_error {
			return tool_error_detail(.Internal, .Internal, "outputSchema requires structuredContent", "$", allocator)
		}
		return adjusted
	}

	value, parse_err := json.parse_string(adjusted.structured_content, parse_integers = true, allocator = allocator)
	if parse_err != nil {
		return tool_error_detail(.Internal, .Internal, "structuredContent must be valid JSON", "$", allocator)
	}

	if tool.defn.output_schema != "" && !adjusted.is_error {
		validation := validate_json_fragment(tool.defn.output_schema, value, allocator)
		if !validation.valid {
			return tool_error_detail(.Internal, .Internal, validation.message, validation.path, allocator)
		}
		_ensure_structured_text(&adjusted, allocator)
	}
	return adjusted
}
