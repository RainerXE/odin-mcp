// types.odin — Core MCP protocol types, constants, and the MCPServer struct.
package mcp

import "base:runtime"
import "core:encoding/json"

// ── JSON-RPC 2.0 ID ───────────────────────────────────────────────────────────
// Number ids keep integers and fractional values distinct; never coerce a
// fractional id to an integer.
RPCID :: union { i64, f64, string }

// Maximum length of one newline-delimited stdio message, excluding the line
// terminator. Used when MCPServer.max_message_bytes is not set.
DEFAULT_MAX_MESSAGE_BYTES :: 4 * 1024 * 1024

// ── Incoming message ──────────────────────────────────────────────────────────
MCPRequest :: struct {
    id:     RPCID,
    method: string,
    params: json.Value,
}

// ── Error codes ───────────────────────────────────────────────────────────────
ERR_PARSE_ERROR      :: -32700
ERR_INVALID_REQUEST  :: -32600
ERR_METHOD_NOT_FOUND :: -32601
ERR_INVALID_PARAMS   :: -32602
ERR_INTERNAL_ERROR   :: -32603
ERR_UNSUPPORTED_PROTOCOL_VERSION :: -32022
ERR_MISSING_REQUIRED_CLIENT_CAPABILITY :: -32021

// Protocol versions supported by the dual-era server. MCP_PROTOCOL_VERSION is
// retained as the legacy name for compatibility with existing consumers.
MCP_PROTOCOL_VERSION_LEGACY :: "2025-11-25"
MCP_PROTOCOL_VERSION_MODERN :: "2026-07-28"
MCP_PROTOCOL_VERSION :: MCP_PROTOCOL_VERSION_LEGACY

// Reserved modern protocol metadata keys, carried in params._meta.
MCP_METADATA_PREFIX                :: "io.modelcontextprotocol/"
MCP_PROTOCOL_VERSION_META_KEY      :: "io.modelcontextprotocol/protocolVersion"
MCP_CLIENT_INFO_META_KEY           :: "io.modelcontextprotocol/clientInfo"
MCP_CLIENT_CAPABILITIES_META_KEY   :: "io.modelcontextprotocol/clientCapabilities"
MCP_SERVER_INFO_META_KEY           :: "io.modelcontextprotocol/serverInfo"
MCP_PROGRESS_TOKEN_META_KEY        :: "io.modelcontextprotocol/progressToken"
MCP_SUBSCRIPTION_ID_META_KEY       :: "io.modelcontextprotocol/subscriptionId"
MCP_TASKS_EXTENSION                :: "io.modelcontextprotocol/tasks"

Protocol_Era :: enum {
    Legacy,
    Modern,
}

Cache_Scope :: enum {
    Private,
    Public,
}

// ── Server ────────────────────────────────────────────────────────────────────

// MCPServer holds server identity, registered tools, resources, prompts,
// optional shared context, and optional middleware.
MCPServer :: struct {
    name:         string,
    version:      string,
    title:        string,
    tools:        [dynamic]Tool,
    resources:    [dynamic]Resource_Def,
    prompts:      [dynamic]Prompt_Def,

    // user_context is passed to Context_Tool_Handler / Context_Resource_Handler
    // / Context_Prompt_Handler calls.  Set with server_set_context.
    user_context: rawptr,

    // middleware hooks — both are optional (nil = no hook).
    middleware:   Middleware,

    // validation — when true, required fields are checked before dispatch.
    validate_input: bool,

    // max_message_bytes bounds the raw byte length of one stdio message.
    // Zero (the value set by server_init) means DEFAULT_MAX_MESSAGE_BYTES.
    max_message_bytes: int,

    // Optional modern discovery instructions. Empty omits the field.
    instructions: string,

    // Supported protocol versions for discovery and version errors. Nil or
    // empty selects the default modern + legacy pair.
    supported_versions: []string,

    // Modern cache hints. The defaults are ttlMs=0 and cacheScope=private;
    // hosts can opt into longer-lived or public cacheable catalogues.
    cache_ttl_ms: int,
    cache_scope: Cache_Scope,

    // Explicit-api allocation and observability state. Legacy server_init
    // leaves owns_config false and observer nil.
    allocator:     runtime.Allocator,
    arena:         runtime.Arena,
    owns_config:   bool,
    observer:      ^Observer,

    // Optional extension handlers are borrowed host state. The host keeps them
    // alive until destroy and synchronizes any mutation with dispatch.
    task_store:    ^Task_Store,
    subscriptions: ^Subscription_Handler,
}
