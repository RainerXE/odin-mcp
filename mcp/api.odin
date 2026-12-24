// api.odin — Explicit embeddable server, dispatch, and request context types.
package mcp

import "base:runtime"
import "core:encoding/json"

// Server is the explicit-api name for MCPServer. Both names share one
// implementation so legacy and explicit-api consumers can coexist.
Server :: MCPServer
Request_ID :: RPCID

Cache_Config :: struct {
    default_ttl_ms:  int,
    default_scope:   Cache_Scope,
}

Limits :: struct {
    max_message_bytes: int,
}

Server_Config :: struct {
    name:               string,
    version:            string,
    title:              string,
    instructions:       string,
    supported_versions: []string,
    cache:              Cache_Config,
    limits:             Limits,
    observer:           ^Observer,
    user_context:       rawptr,
    validate_input:     bool,
}

Init_Error :: enum {
    None,
    Invalid_Config,
    Out_Of_Memory,
}

Registration_Error :: enum {
    None,
    Invalid_Lifecycle,
    Invalid_Definition,
    Invalid_Handler,
    Duplicate_Name,
    Invalid_Schema,
}

Dispatch_Status :: enum {
    Ok,               // response contains a JSON-RPC result or error
    Notification,     // no response is required
    Invalid_Context,  // host supplied a nil server/context/allocator
}

// Implementation strings are borrowed from the parsed request and remain valid
// only for the duration of dispatch.
Implementation :: struct {
    name:    string,
    title:   string,
    version: string,
}

Request_Meta :: struct {
    client_info:         Implementation,
    client_capabilities: json.Value,
    raw:                 json.Value,
}

// Request_Context is owned by the host. The library borrows it for one
// dispatch and never retains it or any pointer into request-owned memory.
Request_Context :: struct {
    allocator:        runtime.Allocator,
    server_user_data: rawptr,
    tool_user_data:   rawptr,
    host_user_data:   rawptr,
    request_id:       Request_ID,
    protocol:         Protocol_Era,
    protocol_version: string,
    meta:             Request_Meta,
    raw_request:      string,
}
