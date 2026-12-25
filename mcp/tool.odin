// tool.odin — Tool registration types, result types, and handler signatures.
package mcp

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "base:runtime"

// ── Handler signatures ────────────────────────────────────────────────────────

// Simple_Tool_Handler is the standard handler signature.
// Use this when the tool needs only the request parameters.
Simple_Tool_Handler :: #type proc(
    params:    json.Value,
    allocator: runtime.Allocator,
) -> Tool_Result

// Context_Tool_Handler receives the server's user_context pointer in addition
// to the request parameters.  Cast ctx to your concrete server-state type.
Context_Tool_Handler :: #type proc(
    ctx:       rawptr,
    params:    json.Value,
    allocator: runtime.Allocator,
) -> Tool_Result

// Request_Tool_Handler receives the complete host-owned request context.
Request_Tool_Handler :: #type proc(
    ctx:    ^Request_Context,
    params: json.Value,
) -> Tool_Result

// ToolHandler is a backward-compatible alias for Simple_Tool_Handler.
// Deprecated: use Simple_Tool_Handler or Context_Tool_Handler.
ToolHandler :: Simple_Tool_Handler

// ── Tool definition ───────────────────────────────────────────────────────────

Tool_Annotations :: struct {
    title:        string,
    read_only:    Optional_Bool,
    destructive:  Optional_Bool,
    idempotent:   Optional_Bool,
    open_world:   Optional_Bool,
}

// ToolDefinition describes a tool for the tools/list response. Schema and meta
// fields are raw JSON fragments; empty optional fields are omitted.
ToolDefinition :: struct {
    name:          string,
    description:   string,
    input_schema:  string, // verbatim JSON Schema object
    title:         string,
    output_schema: string,
    annotations:   Tool_Annotations,
    meta:          string,
}

// Tool pairs a definition with exactly one handler.
Tool :: struct {
    defn:            ToolDefinition,
    simple_handler:  Simple_Tool_Handler,   // nil when another handler is used
    context_handler: Context_Tool_Handler,  // nil when another handler is used
    request_handler: Request_Tool_Handler,  // nil when another handler is used
    user_data:       rawptr,
}

// RegisteredTool is a backward-compatible alias for Tool.
// Deprecated: use Tool directly.
RegisteredTool :: Tool

// ── Tool result ───────────────────────────────────────────────────────────────

Tool_Result_Kind :: enum {
    Complete,
    Input_Required,
    Task,
}

// Tool_Result is the return type for all tool handlers. structured_content and
// meta are optional raw JSON fragments. New fields are zero-value compatible
// with the original text-only result. Input_Required and Task ignore the
// complete-result content fields and use their extension-specific payloads.
Tool_Result :: struct {
    content:            []Tool_Content,
    is_error:           bool,
    error_kind:         Tool_Error_Kind,
    error_message:      string,
    structured_content: string,
    meta:               string,
    error_taxonomy:     Error_Taxonomy,
    kind:               Tool_Result_Kind,
    input_requests:     string,
    request_state:      string,
    has_request_state:  bool,
    task:               Task,
}

// ── Constructors ──────────────────────────────────────────────────────────────

// tool_ok returns a successful Tool_Result with a single text content item.
tool_ok :: proc(text: string, allocator: runtime.Allocator) -> Tool_Result {
    content   := make([]Tool_Content, 1, allocator)
    content[0] = text_content(text)
    return Tool_Result{content = content, is_error = false, error_kind = .None}
}

// tool_ok_content wraps a host-provided content slice without copying it.
tool_ok_content :: proc(content: []Tool_Content) -> Tool_Result {
    return Tool_Result{content = content, is_error = false, error_kind = .None}
}

// tool_ok_structured compacts structured_json and uses the same serialization
// for structuredContent and a backward-compatible text content block.
tool_ok_structured :: proc(structured_json: string, allocator: runtime.Allocator) -> (Tool_Result, bool) {
    compact, ok := json_compact_fragment(structured_json, allocator)
    if !ok { return Tool_Result{}, false }
    content := make([]Tool_Content, 1, allocator)
    content[0] = text_content(compact)
    return Tool_Result{
        content = content,
        is_error = false,
        error_kind = .None,
        structured_content = compact,
    }, true
}

// tool_error returns a failure Tool_Result with a structured error kind.
tool_error :: proc(kind: Tool_Error_Kind, message: string, allocator: runtime.Allocator) -> Tool_Result {
    content   := make([]Tool_Content, 1, allocator)
    content[0] = text_content(message)
    return Tool_Result{
        content        = content,
        is_error       = true,
        error_kind     = kind,
        error_message  = message,
        error_taxonomy = error_taxonomy_for_kind(kind),
    }
}

// tool_error_detail returns an execution error with machine-readable detail in
// structuredContent and a human-readable text content block.
tool_error_detail :: proc(kind: Tool_Error_Kind, taxonomy: Error_Taxonomy, message: string, path: string, allocator: runtime.Allocator) -> Tool_Result {
    content := make([]Tool_Content, 1, allocator)
    content[0] = text_content(message)

    b := strings.builder_make(allocator)
    strings.write_string(&b, `{"error":{"kind":`)
    json_escape_string(&b, error_kind_name(kind))
    strings.write_string(&b, `,"taxonomy":`)
    json_escape_string(&b, error_taxonomy_name(taxonomy))
    strings.write_string(&b, `,"message":`)
    json_escape_string(&b, message)
    if path != "" {
        strings.write_string(&b, `,"path":`)
        json_escape_string(&b, path)
    }
    strings.write_string(&b, `}}`)

    return Tool_Result{
        content = content,
        is_error = true,
        error_kind = kind,
        error_message = message,
        structured_content = strings.to_string(b),
        error_taxonomy = taxonomy,
    }
}

// tool_invalid returns a failure Tool_Result for missing or invalid parameters.
tool_invalid :: proc(field: string, reason: string, allocator: runtime.Allocator) -> Tool_Result {
    msg := fmt.aprintf("invalid param '%s': %s", field, reason, allocator = allocator)
    return tool_error(.Invalid_Params, msg, allocator)
}
