package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import mcp "../../mcp"

analyse :: proc(ctx: ^mcp.Request_Context, params: json.Value) -> mcp.Tool_Result {
	result, ok := mcp.tool_ok_structured(`{"errors":2,"warnings":4,"diagnostics":[{"file":"renderer.odin","line":127,"severity":"error","message":"Type mismatch"}]}`, ctx.allocator)
	if !ok {
		return mcp.tool_error(.Internal, "could not encode diagnostics", ctx.allocator)
	}
	return result
}

main :: proc() {
	server: mcp.Server
	if mcp.init(&server, mcp.Server_Config{
		name = "odin-mcp-in-memory",
		version = "1.0.0",
		validate_input = true,
	}, context.allocator) != .None {
		panic("mcp.init failed")
	}
	defer mcp.destroy(&server)

	if mcp.register_tool(&server, mcp.Tool{
		defn = mcp.ToolDefinition{
			name = "analyse",
			description = "Return machine-readable Odin diagnostics",
			input_schema = `{"type":"object","required":["file"],"properties":{"file":{"type":"string"}},"additionalProperties":false}`,
			output_schema = `{"type":"object","required":["errors","warnings","diagnostics"],"properties":{"errors":{"type":"integer"},"warnings":{"type":"integer"},"diagnostics":{"type":"array","items":{"type":"object","required":["file","line","severity","message"],"properties":{"file":{"type":"string"},"line":{"type":"integer"},"severity":{"type":"string","enum":["error","warning"]},"message":{"type":"string"}},"additionalProperties":false}}},"additionalProperties":false}`,
		},
		request_handler = analyse,
	}) != .None {
		panic("mcp.register_tool failed")
	}

	request_arena: runtime.Arena
	if runtime.arena_init(&request_arena, 64 * 1024, context.allocator) != nil {
		panic("request arena initialization failed")
	}
	defer runtime.arena_destroy(&request_arena)

	ctx := mcp.Request_Context{allocator = runtime.arena_allocator(&request_arena)}
	request := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"analyse","arguments":{"file":"renderer.odin"}}}`
	response, status := mcp.dispatch(&server, transmute([]u8)request, &ctx)
	if status != .Ok {
		panic("mcp.dispatch failed")
	}
	fmt.println(response)
}
