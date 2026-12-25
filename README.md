# odin-mcp

An embeddable, dependency-free [Model Context Protocol](https://modelcontextprotocol.io) library for the [Odin programming language](https://odin-lang.org). It handles protocol messages, tool/resource/prompt registration, validation, and dispatch while the host application retains control of transport, execution, memory, and lifecycle.

Supports legacy `2025-11-25` initialization and modern `2026-07-28` per-request semantics in the same process, without process-wide protocol selection.

> **Package layout:** import `mcp/`. The `.odin` files in the repository root are the deprecated v1 package and will be removed in a future breaking release.

## Highlights

- **Embeddable dispatch** — explicit `init`, registration, and `dispatch` APIs; no mandatory background threads, network listeners, event loops, singletons, or external services.
- **Dual-era protocol** — legacy `initialize` and modern `server/discover`, namespaced metadata, `resultType`, and configurable cache hints.
- **Structured results** — `structuredContent`, `outputSchema`, tool annotations, opt-in input validation, and typed errors.
- **Cooperative execution** — cancellation tokens, deadlines, progress callbacks, and host-controlled workers.
- **Optional extensions** — multi round-trip requests (MRTR), host-backed Tasks, and host-driven subscriptions.

---

## Quick start (legacy stdio convenience)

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

## Embeddable in-memory API

The explicit API keeps transport, execution, and request allocation with the
host. It does not read stdin, write stdout, start threads, open listeners, or
select a process-wide protocol era.

```odin
server: mcp.Server
err := mcp.init(&server, mcp.Server_Config{
    name = "my-server",
    version = "1.0.0",
    validate_input = true,
}, context.allocator)
defer mcp.destroy(&server)

reg_err := mcp.register_tool(&server, mcp.Tool{
    defn = mcp.ToolDefinition{
        name = "analyse",
        input_schema = `{"type":"object"}`,
        output_schema = `{"type":"object"}`,
    },
    request_handler = my_handler,
})

ctx := mcp.Request_Context{allocator = request_allocator}
response, status := mcp.dispatch(&server, request_bytes, &ctx)
// status == .Ok: response is a JSON-RPC result or error.
// status == .Notification: no response is required.
// status == .Invalid_Context: the host supplied an invalid server/context.
// status == .Subscription: response is a subscription acknowledgement notification.
```

Raw dispatch preserves integer request IDs exactly. For compatibility with the
original stdio adapter, tool, resource, and prompt handler parameters represent
JSON numbers as `json.Float` in both protocol eras. The validator accepts
mathematically integral floats as JSON Schema integers so opt-in validation
behaves consistently without changing that existing handler contract. New
extension-facing values are deliberately different: MRTR `input_responses` and
raw params passed to task/subscription callbacks retain `json.Integer` when the
wire value is an integer, avoiding precision loss for host-defined payloads.
Legacy requests continue to ignore unknown MRTR fields rather than rejecting
them as modern requests do.

`request_allocator` and `request_bytes` are supplied by the host. The response
is allocated from `ctx.allocator`; release the request arena only after the
response has been consumed. See `examples/02_in_memory/main.odin` for a complete
program and `examples/03_structured_stdio/main.odin` for the optional
synchronous stdio adapter (`mcp.serve_stdio`). The older `server_init`,
`server_register_*`, and `server_run` entry points remain available for existing
consumers; `server_run` is a compatibility wrapper around `serve_stdio`.

## Execution control

### Cancellation and deadlines

`Cancellation_Token` is host-owned storage with an atomic cancellation flag. Its
zero value means “not cancelled”; use `cancellation_token_init` to reset it,
`cancellation_token_cancel` to request cancellation from any thread, and
`cancellation_token_is_cancelled` to poll it. Keep the token alive until every
worker using it has finished, and do not copy a token while it is shared.

```odin
token: mcp.Cancellation_Token
mcp.cancellation_token_init(&token)
ctx := mcp.Request_Context{
    allocator = request_allocator,
    cancellation = &token,
    deadline = time.time_add(time.now(), 5 * time.Second),
}
response, status := mcp.dispatch(&server, request_bytes, &ctx)
```

Request-aware tool handlers can call `request_cancellation_status(ctx)` or
`request_cancellation_requested(ctx)` and return promptly. The status is
`.None`, `.Cancelled`, or `.Deadline_Exceeded`; a zero `deadline` disables the
deadline check. Dispatch checks before invocation and again after the handler:
a pre-cancelled or expired call skips the handler, and a successful handler
result is replaced by a typed cancelled or timeout result if cancellation was
requested while it ran. An existing handler error is preserved. This is
cooperative cancellation, not forced thread termination.

The in-memory `dispatch` function returns the resulting response to the host.
The synchronous stdio adapter suppresses the final response when the status is
`.Cancelled`, while still allowing a deadline/timeout error response. A host
worker must apply the same output policy required by its transport. Incoming
`notifications/cancelled` messages emit the observer event in core `dispatch`;
the host routes their top-level `params.requestId` to the appropriate token.
Modern cancellation messages also offer the ID to the optional subscription
cancel callback. Other transports can use `cancellation_request_id(raw,
allocator)`; string IDs borrow from that allocator. Hosts that handle a
notification themselves must forward it to `dispatch` if they want observer
events or subscription cancellation routing.

### Progress

`Request_Context.progress` is an optional synchronous callback with this shape:

```odin
Progress_Callback :: #type proc(
    user_data: rawptr,
    token: string,
    current: i64,
    total: i64,
    message: string,
)
```

Set `progress_user_data` alongside the callback. Handlers report with
`report_progress(ctx, current, total, message)`. It is a no-op when the callback
or token is absent. Legacy requests use `_meta.progressToken`; modern requests
use `_meta['io.modelcontextprotocol/progressToken']`. String, integer, and
floating-point tokens are accepted and numeric tokens are converted to strings
in the request allocator. Token and callback payloads are borrowed only for the
callback; copy them if the host retains them.

`build_progress_notification(token, current, total, message, allocator)` builds
the standard `notifications/progress` JSON-RPC message. `serve_stdio` installs a
callback that writes this notification automatically. Host workers can install
their own callback and use `write_string_message` or another transport, with
output synchronization owned by the host.

### Host workers and split stdio

`dispatch` is already the execution seam: a host may call it on any worker with
a distinct request arena and `Request_Context`. For stdio,
`serve_stdio_with_callback(server, callback, user_data)` separates bounded frame
reading from execution. It creates no workers and performs no dispatch or
response writes. The callback receives a `Stdio_Message` whose `kind` is one of
`.Request`, `.Notification`, `.Cancellation`, `.Invalid`, or `.Too_Large`.
Cancellation messages include `cancellation_id` and `has_cancellation_id` from
the standard top-level `requestId`; `request_id_equal` helps route numeric and
string IDs without conflating their JSON types.

The callback's `raw` bytes, method, and parsed IDs are borrowed only until it
returns. Copy anything needed by an asynchronous worker before returning.
`.Invalid` retains the raw frame so the host can dispatch it for a parse error;
`.Too_Large` has no raw bytes and lets the host choose and synchronize its error
response. Blank frames are skipped. The host owns the active-request map,
worker lifecycle, cancellation routing, stdout serialization, and server
teardown. See `examples/04_async_cancel/main.odin` for a complete host-thread
example and `examples/05_progress_stdio/main.odin` for synchronous progress.

## Optional extensions

Extensions are opt-in through `Server_Config`, use the same in-memory `dispatch`
seam, and are modern-protocol features. Legacy method handling and legacy
`initialize` capabilities remain unchanged. See
`examples/06_extensions/main.odin` for a complete host-owned example.

### Multi round-trip requests (MRTR)

A request-aware tool handler can return `tool_input_required` instead of a final
result. The constructor validates and compacts `inputRequests` and accepts an
opaque `requestState`; at least one field is required.

```odin
result, ok := mcp.tool_input_required(`{
    "confirm": {
        "method": "elicitation/create",
        "params": {
            "mode": "form",
            "message": "Continue?",
            "requestedSchema": {"type": "object"}
        }
    }
}`, "opaque-state", ctx.allocator)
```

Modern `tools/call` responses then use `resultType: "input_required"`. The client
retries the original method with a new JSON-RPC ID and top-level
`params.inputResponses` and, when supplied, `params.requestState`. Request
handlers read these through `ctx.input_responses`, `ctx.request_state`, and
`request_input_response(ctx, key)`. Use `request_handler` for retries: simple and
context handlers do not receive the request context. MRTR response generation is
currently implemented for `tools/call`, not `resources/read` or `prompts/get`.

The library checks method-level client capabilities for `elicitation/create`,
`sampling/createMessage`, and `roots/list`, returning standard `-32021` errors
when required capabilities are absent. Handlers remain responsible for
mode-specific elicitation/sampling options and request schemas. No direct
sampling or roots implementation is added. `requestState` is attacker-controlled:
handlers must validate its integrity and, when it influences authorization or
business logic, bind it to the principal, request, and a short expiry. The library
does not retain MRTR state between calls.

### Host-backed Tasks

`Server_Config.task_store` accepts a host-owned `Task_Store` with synchronous
`create`, `get`, `update`, and `cancel` callbacks. All four are required when the
extension is enabled. The server advertises
`capabilities.extensions['io.modelcontextprotocol/tasks']` only for a complete
store, and requires the client to declare the same extension per request.

A tool returns `tool_task(Task{...})`. Before dispatch returns `resultType:
"task"`, the create callback must persist its own copy and return `.Ok`; this is
the library's durability seam, not a database implementation. The host owns task
ID entropy, ISO 8601 timestamps, execution, scheduling, retention, and
synchronization. Creation validates status-specific payloads and inputRequest
structure and capabilities before persistence, so malformed tasks are not
stored; every poll rechecks the polling client's capabilities. The creation
response itself carries the base Task fields. Callback inputs are borrowed and
must be copied when retained.
Lookup results must remain valid through serialization, typically by allocating
them from `ctx.allocator` or immutable host storage.

`tasks/get` returns the host's detailed task with `resultType: "complete"`:
`working`, `input_required` plus `inputRequests`, `completed` plus `result`,
`failed` plus a JSON-RPC `error`, or `cancelled`. `tasks/update` passes borrowed
`inputResponses` to the host and acknowledges with an empty complete result;
the host ignores unknown/already-satisfied keys and resumes execution.
`tasks/cancel` is likewise a cooperative host callback. Unknown tasks map to
`-32602`, store failures to `-32603`, and missing capabilities to `-32021`.
Tool-level `isError: true` results belong in a `completed` task, not a `failed`
task. The library starts no workers and stores no tasks.

### Host-driven subscriptions

`Server_Config.subscriptions` accepts a `Subscription_Handler` containing host
capabilities, a `listen` callback, and an optional `cancel` callback. The host
owns active streams, event sources, and output synchronization; the library
keeps no subscription registry. Discovery advertises the configured list-change
and resource-subscription flags.

For `subscriptions/listen`, dispatch validates the requested filter and calls
the host with the supported subset. The acknowledgement is intersected with
both the request and host capabilities, so unsupported or unrequested events
are omitted. Success returns `Dispatch_Status.Subscription`: the response string
is a `notifications/subscriptions/acknowledged` notification, not a final
JSON-RPC response. The host must emit that acknowledgement before any event and
keep the stream open. The synchronous stdio adapter writes the acknowledgement
and continues reading; split/custom transports must handle the status
explicitly. Synchronous stdio still needs a host event source, such as a later
host callback or a host thread, and that source must serialize its writes with
adapter output; otherwise the acknowledged stream remains open until
cancellation or transport close. Use split callback mode when the host cannot
provide that synchronization. The listen callback must not emit events before
dispatch returns.

Hosts emit only acknowledged event types with
`build_subscription_notification(subscription_id, method, params_json,
allocator)`, which adds the exact request ID under
`_meta['io.modelcontextprotocol/subscriptionId']`. Modern cancellation notifications
offer their target ID to the host's cancel callback. For graceful server-side
shutdown, `build_subscription_closed_response` creates the final complete
response with the same subscription metadata. Task ID filters additionally
require the Tasks capability and a configured task store.

## API

### Lifecycle

```odin
// Explicit, checked, arena-owned lifecycle:
init(s: ^Server, cfg: Server_Config, allocator: runtime.Allocator) -> Init_Error
destroy(s: ^Server)
register_tool(s: ^Server, tool: Tool) -> Registration_Error
register_resource(s: ^Server, res: Resource_Def) -> Registration_Error
register_prompt(s: ^Server, p: Prompt_Def) -> Registration_Error
dispatch(s: ^Server, request_bytes: []u8, ctx: ^Request_Context) -> (string, Dispatch_Status)
serve_stdio(s: ^Server)
serve_stdio_with_callback(s: ^Server, callback: Stdio_Message_Callback, user_data: rawptr)

// Legacy compatibility lifecycle:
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

// Request handler — receives the host-owned context for this dispatch
Request_Tool_Handler :: #type proc(ctx: ^Request_Context, params: json.Value) -> Tool_Result
```

Set exactly one of `simple_handler`, `context_handler`, or `request_handler` on
`Tool`. `Tool.user_data` is available as `ctx.tool_user_data` to request
handlers; `ctx.server_user_data` and `ctx.host_user_data` remain host-controlled.
The request context also exposes the resolved `protocol`, `protocol_version`,
`request_id`, and borrowed `meta` values.

### Tool results and structured data

```odin
tool_ok(text: string, allocator) -> Tool_Result
tool_ok_structured(structured_json: string, allocator) -> (Tool_Result, bool)
tool_ok_content(content: []Tool_Content) -> Tool_Result
tool_error(kind: Tool_Error_Kind, message: string, allocator) -> Tool_Result
tool_error_detail(kind, taxonomy, message, path, allocator) -> Tool_Result
tool_invalid(field: string, reason: string, allocator) -> Tool_Result
```

`tool_ok_structured` validates and compacts a JSON fragment, emits it as
`structuredContent`, and supplies the same JSON as a text content block for
legacy consumers. `Tool_Result.meta` is an optional raw JSON object fragment.
`Tool_Error_Kind` values are `None`, `Invalid_Params`, `Not_Found`, `Conflict`,
`Unavailable`, `Timeout`, `Cancelled`, and `Internal`; `Error_Taxonomy`
distinguishes `Internal`, `Protocol`, and `Validation` failures.

Content constructors cover text, image, audio, resource links, and embedded
text or blob resources:

```odin
text_content(text)
image_content(base64_data, mime_type)
audio_content(base64_data, mime_type)
resource_link(uri, name)
embedded_text_resource(uri, text, mime_type)
embedded_blob_resource(uri, base64_blob, mime_type)
```

Tool definitions accept `title`, `output_schema`, `meta`, and `annotations`.
Annotation booleans use `Optional_Bool{set = true, value = ...}`: the zero value
omits the field, while `set = true, value = false` emits an explicit `false`.
Content and resource annotations support `audience`, `priority`, and
`last_modified`; optional numbers and integers use the same `set` convention.

### Validation

Checked registration rejects malformed JSON schema fragments and duplicate or
invalid definitions. With `Server_Config.validate_input = true`, tool arguments
are checked before the handler runs. Successful results for a tool with an
`output_schema` must contain conforming `structuredContent`; a text fallback is
added when needed. Invalid structured JSON or output is returned as a typed tool
error instead of being serialized as `null`.

The deliberately small validator supports `type`, `required`, `properties`,
`additionalProperties`, `items`, `enum`, and `const`, with paths such as
`$.tags[1]`. It is not a complete JSON Schema 2020-12 implementation. Traversal
is bounded by `DEFAULT_VALIDATION_MAX_DEPTH` (32) and
`DEFAULT_VALIDATION_MAX_NODES` (4096), configurable through `Validation_Options`
when calling the validation helpers directly.

### Resources

```odin
Resource_Def :: struct {
    uri:             string,
    name:            string,
    title:           string,
    description:     string,
    mime_type:       string,
    size:            Optional_Int,
    annotations:     Content_Annotations,
    meta:            string,
    simple_handler:  Resource_Handler,         // or
    context_handler: Context_Resource_Handler,
}

resource_ok(content: string, mime: string) -> Resource_Result
resource_ok_blob(base64_blob: string, mime: string) -> Resource_Result
resource_error(msg: string)               -> Resource_Result
resource_error_kind(kind: Tool_Error_Kind, msg: string) -> Resource_Result
```

Resource results can carry text or base64 blob content and optional `_meta`.
Unknown resources retain the legacy `-32601` mapping and use `-32602` for
modern requests.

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

### Observers

`Server_Config.observer` optionally installs synchronous callbacks for request
receipt, validation, tool start/end, cancellation notifications, errors, and
response serialization. All callbacks are nil by default. Payload capture is
separately opt-in with `capture_payload`; when enabled, an optional `redact`
callback can replace each payload before it reaches an observer. Observer and
`user_data` pointers are borrowed and must remain valid until `destroy`.
Event context pointers and payloads are borrowed only for the callback's
duration; observers must copy anything they retain. Observers are intended for
host-owned tracing, metrics, and evaluation; the library has no logging-framework
dependency.

---

## Memory model and ownership

| Data | Owner and lifetime |
| --- | --- |
| Explicit server configuration and registrations | `init` deep-copies configuration strings, supported versions, definitions, schemas, and metadata into the server's arena. `destroy` releases that arena. |
| Legacy server configuration and registrations | `server_init` and `server_register_*` retain borrowed strings, slices, and definitions. The host keeps them alive and calls `destroy` to release only the dynamic arrays. |
| Request bytes and `Request_Context` | Borrowed for one `dispatch` call. The library stores no request pointers beyond the host-provided context; request-derived context fields are valid only during dispatch. |
| Parsed request values and response | Allocated from `ctx.allocator` and owned by the host. The host releases the request arena after consuming the response. |
| Handler result strings and slices | Must remain valid through serialization. Allocate them with the handler's request allocator (or use static storage); do not return stack-backed slices. |
| Observer, callback user data, and context user data | Borrowed host state; the host controls its lifetime and synchronization. |
| Cancellation tokens | Host-owned and kept alive until all users finish. The flag is atomic; the token object itself must not be copied while shared. |
| Progress callbacks and tokens | Callback and user data are host-owned. Request-derived token strings are valid during dispatch/callback only; numeric tokens are formatted in the request allocator. |
| Split stdio messages | Raw frames and parsed fields are borrowed only for the callback. Asynchronous hosts copy them into worker-owned memory before returning. |
| MRTR retry values | `input_responses` and `request_state` are request-derived and valid only during dispatch. Handlers copy anything needed afterwards. |
| Task stores and tasks | Store pointers are borrowed host state. Create/update inputs are borrowed; the host persists copies. Lookup results must remain valid through serialization and are not retained by the library. |
| Subscription handlers and filters | Handler pointers are borrowed host state. IDs and filter slices are borrowed during callbacks; active stream state and acknowledged slices must be copied or kept valid through serialization. |
| Extension response builders | Returned strings and intermediate fragments use the supplied allocator. Request-scoped builders should use the request arena; host event builders use host-owned storage. |

An explicit `Server` must not be copied after `init`: its arena allocator points
into the server value. Call `destroy` before reinitializing a server. `destroy`
is safe on a zero server. Checked registration requires explicit `init`; legacy
registration remains borrowed and unchanged.

`dispatch` temporarily uses `ctx.allocator` as the calling thread's temporary
allocator and restores the previous allocator before returning. The synchronous
stdio adapter uses `context.temp_allocator` and releases it after each message.
In callback mode, frame-classification allocations are likewise released after
the callback; workers must use their own arenas for retained requests and
responses. Long-lived host state should be allocated independently and passed
through `user_context`, `Tool.user_data`, or `Request_Context` fields.

## Thread safety and execution

The library creates no background threads, event loops, listeners, singletons,
or global protocol selection. Independent server instances can coexist in one
process. Once registration is complete, dispatch reads server state without
mutating it; concurrent dispatches on the same server are supported with
distinct `Request_Context` values when handlers, user data, middleware,
observer callbacks, task stores, and subscription handlers are thread-safe.
Extension callbacks run synchronously on the dispatching thread. Registration and `destroy` require external
synchronization and must not race dispatch. A `Request_Context` is mutable
dispatch state and must not be shared by concurrent calls.

`serve_stdio` and `server_run` block the calling thread until EOF or an
unrecoverable I/O error; teardown remains with the host. `serve_stdio_with_callback`
returns after EOF and leaves all worker and output synchronization to the host.
Cancellation tokens are atomic, but request contexts, progress callbacks, and
handler user data still require the synchronization described above. Hosts must
join workers before destroying their arenas, tokens, callback state, or server.
The library itself never starts a worker or active-request/subscription registry.

---

## Protocol

The library supports both MCP protocol generations over the same stdio server:

| Feature | Legacy `2025-11-25` | Modern `2026-07-28` |
| --- | --- | --- |
| Opening | `initialize` | `server/discover` |
| Version | Legacy handshake | Per request in `params._meta` |
| Successful result | Existing wire format | `resultType: "complete"` |
| Cache hints | Not added | `ttlMs` and `cacheScope` on cacheable results |
| MRTR / Tasks / subscriptions | Not added | Opt-in through handlers and host callbacks |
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

For legacy servers, the optional `supported_versions` slice and `instructions`
string are borrowed configuration and must remain valid while the server is in
use; explicit `init` copies them into the server arena. Nil or empty
`supported_versions` selects the default modern + legacy pair. Lists retain
registration order. `notifications/cancelled` is recognized without a response;
core dispatch emits its observer event, while the split adapter exposes the
standard top-level `requestId` for host routing to a cancellation token. Modern
cancellations also offer that ID to the optional subscription cancel callback.
Progress tokens are read from legacy `progressToken` or modern
`io.modelcontextprotocol/progressToken` metadata, and adapters or hosts emit
`notifications/progress` using the same token.

Each JSON-RPC message is UTF-8 JSON on one line followed by `\n`, as required by
the MCP stdio transport. The server accepts `notifications/initialized` and
keeps the older `initialized` spelling temporarily for compatibility.

Robustness limits:

- One message may be at most `MCPServer.max_message_bytes` bytes (default
  `DEFAULT_MAX_MESSAGE_BYTES` = 4 MiB). Longer lines are discarded up to the
  next newline. The synchronous adapter answers with JSON-RPC `-32600`; split
  mode delivers `.Too_Large` so the host can produce a synchronized response.
  The server keeps running.
- Blank and whitespace-only lines are skipped.
- Fractional JSON-RPC number ids are echoed back unchanged (never truncated).

Supported methods are `initialize` (legacy), `server/discover` (modern),
`notifications/initialized`, `notifications/cancelled`, `ping` (legacy),
`tools/list`, `tools/call`, `resources/list`, `resources/read`, `prompts/list`,
and `prompts/get`. Configured modern extensions add `tasks/get`, `tasks/update`,
`tasks/cancel`, and `subscriptions/listen`.

Run the protocol checks with:

```sh
odin test mcp
odin build examples/01_basic_stdio -out:build/example
odin build examples/02_in_memory -out:build/in_memory
odin build examples/03_structured_stdio -out:build/structured_stdio
odin build examples/04_async_cancel -out:build/async_cancel
odin build examples/05_progress_stdio -out:build/progress_stdio
odin build examples/06_extensions -out:build/extensions
build/in_memory
python3 tests/stdio_smoke.py build/example
python3 tests/structured_stdio_smoke.py build/structured_stdio
python3 tests/async_stdio.py build/async_cancel
python3 tests/progress_stdio.py build/progress_stdio
python3 tests/extensions_example.py build/extensions
python3 tests/protocol_transcripts.py build/extensions tests/extension_fixtures stdio
python3 tests/protocol_transcripts.py build/example
```

---

## Integration

This library is used by [olt](https://github.com/RainerXE/odintooling) — the Odin Language Tools static analyser — as its MCP server transport layer.

---

## License

[MIT](https://en.wikipedia.org/wiki/MIT_License)

> "There is no delight in owning anything unshared." — Seneca
