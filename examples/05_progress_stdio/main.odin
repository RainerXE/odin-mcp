package main

import "core:encoding/json"
import mcp "../../mcp"

_progress_handler :: proc(ctx: ^mcp.Request_Context, params: json.Value) -> mcp.Tool_Result {
	mcp.report_progress(ctx, 1, 2, "half")
	return mcp.tool_ok("done", ctx.allocator)
}

main :: proc() {
	server: mcp.Server
	if mcp.init(&server, mcp.Server_Config{name = "progress-example", version = "1.0.0"}, context.allocator) != .None {
		panic("mcp.init failed")
	}
	defer mcp.destroy(&server)
	if mcp.register_tool(&server, mcp.Tool{
		defn = mcp.ToolDefinition{name = "progress", input_schema = `{"type":"object"}`},
		request_handler = _progress_handler,
	}) != .None {
		panic("mcp.register_tool failed")
	}
	mcp.serve_stdio(&server)
}
