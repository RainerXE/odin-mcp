package main

import "base:runtime"
import "core:encoding/json"
import mcp "../../mcp"

analyse :: proc(params: json.Value, allocator: runtime.Allocator) -> mcp.Tool_Result {
	result, ok := mcp.tool_ok_structured(`{"errors":2,"warnings":4,"diagnostics":[{"file":"renderer.odin","line":127,"severity":"error","message":"Type mismatch"}]}`, allocator)
	if !ok {
		return mcp.tool_error(.Internal, "could not encode diagnostics", allocator)
	}
	return result
}

main :: proc() {
	server: mcp.Server
	if mcp.init(&server, mcp.Server_Config{
		name = "odin-mcp-structured-stdio",
		version = "1.0.0",
		validate_input = true,
	}, context.allocator) != .None {
		panic("mcp.init failed")
	}
	defer mcp.destroy(&server)

	if mcp.register_tool(&server, mcp.Tool{
		defn = mcp.ToolDefinition{
			name = "analyse",
			title = "Analyse Odin source",
			description = "Return machine-readable Odin diagnostics",
			input_schema = `{"type":"object","required":["file"],"properties":{"file":{"type":"string"}},"additionalProperties":false}`,
			output_schema = `{"type":"object","required":["errors","warnings","diagnostics"],"properties":{"errors":{"type":"integer"},"warnings":{"type":"integer"},"diagnostics":{"type":"array","items":{"type":"object","required":["file","line","severity","message"],"properties":{"file":{"type":"string"},"line":{"type":"integer"},"severity":{"type":"string","enum":["error","warning"]},"message":{"type":"string"}},"additionalProperties":false}}},"additionalProperties":false}`,
			annotations = mcp.Tool_Annotations{
				read_only = mcp.Optional_Bool{set = true, value = true},
				destructive = mcp.Optional_Bool{set = true, value = false},
			},
		},
		simple_handler = analyse,
	}) != .None {
		panic("mcp.register_tool failed")
	}

	mcp.serve_stdio(&server)
}
