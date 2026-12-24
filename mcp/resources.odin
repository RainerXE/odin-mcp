// resources.odin — MCP resource support (read-only named data endpoints).
package mcp

import "base:runtime"

// Resource_Result is returned by resource handlers. The zero value retains the
// original text-content behavior.
Resource_Result :: struct {
    content:       string,
    mime_type:     string, // e.g. "application/json", "text/plain"
    is_error:      bool,
    error_message: string,
    kind:          Resource_Content_Kind,
    blob:          string, // base64 when kind == .Blob
    meta:          string, // optional raw JSON object fragment
    error_kind:    Tool_Error_Kind,
}

// Resource_Handler is the simple (no-context) resource handler signature.
Resource_Handler :: #type proc(
    uri:       string,
    allocator: runtime.Allocator,
) -> Resource_Result

// Context_Resource_Handler receives the server's user_context in addition.
Context_Resource_Handler :: #type proc(
    ctx:       rawptr,
    uri:       string,
    allocator: runtime.Allocator,
) -> Resource_Result

// Resource_Def describes a single resource.
Resource_Def :: struct {
    uri:              string, // e.g. "olt://rules"
    name:             string, // human-readable name
    description:      string,
    mime_type:        string, // default MIME type for responses

    simple_handler:   Resource_Handler,         // set one
    context_handler:  Context_Resource_Handler, // or the other

    title:            string,
    size:             Optional_Int,
    annotations:      Content_Annotations,
    meta:             string,
}

// resource_ok builds a successful text Resource_Result.
resource_ok :: proc(content: string, mime: string = "application/json") -> Resource_Result {
    return Resource_Result{content = content, mime_type = mime, is_error = false, kind = .Text}
}

// resource_ok_blob builds a successful base64 binary Resource_Result.
resource_ok_blob :: proc(base64_blob: string, mime: string) -> Resource_Result {
    return Resource_Result{blob = base64_blob, mime_type = mime, is_error = false, kind = .Blob}
}

// resource_error builds an internal failure Resource_Result.
resource_error :: proc(msg: string) -> Resource_Result {
    return Resource_Result{content = msg, is_error = true, error_message = msg, kind = .Text, error_kind = .Internal}
}

// resource_error_kind builds a failure with an explicit machine-readable kind.
resource_error_kind :: proc(kind: Tool_Error_Kind, msg: string) -> Resource_Result {
    return Resource_Result{content = msg, is_error = true, error_message = msg, kind = .Text, error_kind = kind}
}
