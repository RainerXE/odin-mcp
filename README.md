# odin-mcp

A minimal, dependency-free [Model Context Protocol](https://modelcontextprotocol.io) server library for the [Odin programming language](https://odin-lang.org).

Lets any Odin program expose tools, resources, and prompts to Claude Code, Claude Desktop, and other MCP clients over stdio in fewer than 40 lines of code.

> **Package layout:** import `mcp/`. The `.odin` files in the repository root are the deprecated v1 package and will be removed in a future breaking release.

---

## Quick start

```odin
package my_server

import mcp "vendor/odin-mcp/mcp"
import "core:encoding/json"
import "base:runtime"

_greet_handler :: proc(params: json.Value, allocator: runtime.Allocator) -> mcp.Tool_Result {
    return mcp.tool_ok(`"Hello from Odin!"`, allocator)
}

main :: proc() {
    s: mcp.MCPServer
    mcp.server_init(&s, "my-server", "1.0.0")

    mcp.server_register_tool(&s, mcp.Tool{
        defn = mcp.ToolDefinition{
            name         = "greet",
            description  = "Say hello",
            input_schema = `{"type":"object","properties":{}}`,
        },
        simple_handler = _greet_handler,
    })

    mcp.server_run(&s)
}
```

Register the server with Claude Code:

```sh
claude mcp add my-server -- /path/to/my_server
```

Or add it manually to `~/.claude.json` (user scope) or `.mcp.json` (project scope):

```json
{
  "mcpServers": {
    "my-server": { "command": "/path/to/my_server", "args": [] }
  }
}
```

---

## API

### Lifecycle

```odin
server_init(s: ^MCPServer, name: string, version: string)
server_set_context(s: ^MCPServer, ctx: rawptr)       // optional shared state
server_register_tool(s: ^MCPServer, tool: Tool)
server_register_resource(s: ^MCPServer, res: Resource_Def)
server_register_prompt(s: ^MCPServer, p: Prompt_Def)
server_run(s: ^MCPServer)                            // blocks until stdin EOF
```

### Tool handler signatures

```odin
// Simple handler — no shared state needed
Simple_Tool_Handler :: #type proc(params: json.Value, allocator: runtime.Allocator) -> Tool_Result

// Context handler — receives the rawptr set via server_set_context
Context_Tool_Handler :: #type proc(ctx: rawptr, params: json.Value, allocator: runtime.Allocator) -> Tool_Result
```

Set exactly one of `simple_handler` or `context_handler` on `Tool`. The other must be `nil`.

### Tool result constructors

```odin
tool_ok(text: string, allocator) -> Tool_Result
tool_error(kind: Tool_Error_Kind, message: string, allocator) -> Tool_Result
tool_invalid(field: string, reason: string, allocator) -> Tool_Result
```

`Tool_Error_Kind` values: `None`, `Invalid_Params`, `Not_Found`, `Conflict`, `Unavailable`, `Timeout`, `Cancelled`, `Internal`.

### Resources

```odin
Resource_Def :: struct {
    uri:             string,
    name:            string,
    description:     string,
    mime_type:       string,
    simple_handler:  Resource_Handler,         // or
    context_handler: Context_Resource_Handler,
}

resource_ok(content: string, mime: string) -> Resource_Result
resource_error(msg: string)               -> Resource_Result
```

### Prompts

```odin
Prompt_Def :: struct {
    name:            string,
    description:     string,
    arguments:       []Prompt_Arg,
    simple_handler:  Prompt_Handler,           // or
    context_handler: Context_Prompt_Handler,
}
```

### Middleware

```odin
Middleware :: struct {
    before_tool: Before_Tool_Hook,   // called before each tool handler
    after_tool:  After_Tool_Hook,    // called after, with elapsed_ms
}
```

Assign to `s.middleware` before calling `server_run`. Both hooks are optional (`nil` = skip).

### JSON helpers

```odin
json_escape_string(b: ^strings.Builder, s: string)
build_success_response(id: RPCID, result: string, allocator) -> string
build_error_response(id: RPCID, code: int, message: string, allocator) -> string
build_tool_result_from(id: RPCID, result: Tool_Result, allocator) -> string
```

---

## Memory model

All per-request allocations use `context.temp_allocator`. The server calls `free_all(context.temp_allocator)` at the end of every loop iteration, so tool handlers can allocate freely without manual cleanup.

Long-lived data (a database handle, cached config, etc.) should be allocated before calling `server_run` and passed in via `server_set_context`.

---

## Protocol

The library supports both MCP protocol generations over the same stdio server:

| Feature | Legacy `2025-11-25` | Modern `2026-07-28` |
| --- | --- | --- |
| Opening | `initialize` | `server/discover` |
| Version | Legacy handshake | Per request in `params._meta` |
| Successful result | Existing wire format | `resultType: "complete"` |
| Cache hints | Not added | `ttlMs` and `cacheScope` on cacheable results |
| `ping` | Supported | Removed by the modern specification |

Modern requests carry these reserved fields in `params._meta`:

```json
{
  "io.modelcontextprotocol/protocolVersion": "2026-07-28",
  "io.modelcontextprotocol/clientInfo": { "name": "client", "version": "1.0" },
  "io.modelcontextprotocol/clientCapabilities": {}
}
```

`protocolVersion` and `clientCapabilities` are required. `clientInfo` is
optional, but when present it must contain string `name` and `version` fields.
Malformed metadata returns `-32602`; an unsupported version returns `-32022`
with `data.supported` and `data.requested`. Metadata-free requests and legacy
extension metadata such as `progressToken` retain legacy semantics. Protocol
selection is per request, so discovery followed by a legacy `initialize` and
then modern requests works without a process-wide era switch.

`server/discover` returns `supportedVersions`, `capabilities`, server identity
in `_meta['io.modelcontextprotocol/serverInfo']`, optional `instructions`, and
cache hints. Modern cacheable operations are `server/discover`, `tools/list`,
`resources/list`, `resources/read`, and `prompts/list`. Tool calls and prompt
gets receive `resultType` but no cache hints. Defaults are `ttlMs = 0` and
`cacheScope = "private"`; hosts can opt into other values per server:

```odin
s.instructions = "Use the registered tools for Odin analysis."
s.cache_ttl_ms = 60_000
s.cache_scope = .Public       // use only for non-user-specific catalogues
// s.supported_versions = []string{"2026-07-28", "2025-11-25"}
```

The optional `supported_versions` slice and `instructions` string are borrowed
configuration and must remain valid while the server is in use. Nil or empty
`supported_versions` selects the default modern + legacy pair. Lists retain
registration order. `notifications/cancelled` is recognized without a response;
cooperative cancellation and progress delivery are planned for the execution
control PR.

Each JSON-RPC message is UTF-8 JSON on one line followed by `\n`, as required by
the MCP stdio transport. The server accepts `notifications/initialized` and
keeps the older `initialized` spelling temporarily for compatibility.

Robustness limits:

- One message may be at most `MCPServer.max_message_bytes` bytes (default
  `DEFAULT_MAX_MESSAGE_BYTES` = 4 MiB). Longer lines are discarded up to the
  next newline and answered with a JSON-RPC `-32600` error; the server keeps
  running.
- Blank and whitespace-only lines are skipped.
- Fractional JSON-RPC number ids are echoed back unchanged (never truncated).

Supported methods are `initialize` (legacy), `server/discover` (modern),
`notifications/initialized`, `notifications/cancelled`, `ping` (legacy),
`tools/list`, `tools/call`, `resources/list`, `resources/read`, `prompts/list`,
and `prompts/get`.

Run the protocol checks with:

```sh
odin test mcp
python3 tests/stdio_smoke.py build/example
python3 tests/protocol_transcripts.py build/example
```

---

## Integration

This library is used by [olt](https://github.com/RainerXE/odintooling) — the Odin Language Tools static analyser — as its MCP server transport layer.

---

## License

[MIT](https://en.wikipedia.org/wiki/MIT_License)

> "There is no delight in owning anything unshared." — Seneca
