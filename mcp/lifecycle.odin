// lifecycle.odin — Explicit server initialization, checked registration, teardown.
package mcp

import "base:runtime"
import "core:encoding/json"
import "core:strings"

DEFAULT_SERVER_ARENA_BLOCK_SIZE :: 64 * 1024

// init initializes an independent server whose long-lived allocations come
// from an arena backed by allocator. The server must not be copied after init.
init :: proc(s: ^Server, cfg: Server_Config, allocator: runtime.Allocator) -> Init_Error {
	if s == nil || cfg.name == "" || cfg.version == "" || allocator.procedure == nil {
		return .Invalid_Config
	}
	if cfg.task_store != nil && !_task_store_configured(cfg.task_store) {
		return .Invalid_Config
	}
	if cfg.subscriptions != nil && cfg.subscriptions.listen == nil {
		return .Invalid_Config
	}

	s^ = {}
	if runtime.arena_init(&s.arena, DEFAULT_SERVER_ARENA_BLOCK_SIZE, allocator) != nil {
		s^ = {}
		return .Out_Of_Memory
	}
	s.owns_config = true
	s.allocator = runtime.arena_allocator(&s.arena)

	s.name = strings.clone(cfg.name, s.allocator)
	s.version = strings.clone(cfg.version, s.allocator)
	s.title = _clone_string(s, cfg.title)
	s.instructions = _clone_string(s, cfg.instructions)
	s.tools = make([dynamic]Tool, s.allocator)
	s.resources = make([dynamic]Resource_Def, s.allocator)
	s.prompts = make([dynamic]Prompt_Def, s.allocator)
	s.user_context = cfg.user_context
	s.validate_input = cfg.validate_input
	s.max_message_bytes = cfg.limits.max_message_bytes
	if s.max_message_bytes <= 0 { s.max_message_bytes = DEFAULT_MAX_MESSAGE_BYTES }
	s.cache_ttl_ms = cfg.cache.default_ttl_ms
	s.cache_scope = cfg.cache.default_scope
	s.observer = cfg.observer
	s.task_store = cfg.task_store
	s.subscriptions = cfg.subscriptions

	if len(cfg.supported_versions) > 0 {
		versions := make([]string, len(cfg.supported_versions), s.allocator)
		for version, i in cfg.supported_versions {
			versions[i] = strings.clone(version, s.allocator)
		}
		s.supported_versions = versions
	}
	return .None
}

// destroy releases all server-owned state. It is safe on a zero server. Legacy
// servers release their dynamic arrays but never free borrowed strings.
destroy :: proc(s: ^Server) {
	if s == nil { return }
	if s.owns_config {
		runtime.arena_destroy(&s.arena)
	} else {
		delete(s.tools)
		delete(s.resources)
		delete(s.prompts)
	}
	s^ = {}
}

@(private)
_clone_string :: proc(s: ^Server, value: string) -> string {
	if value == "" { return "" }
	return strings.clone(value, s.allocator)
}

@(private)
_clone_annotations :: proc(s: ^Server, annotations: Content_Annotations) -> Content_Annotations {
	out := annotations
	out.last_modified = _clone_string(s, annotations.last_modified)
	if len(annotations.audience) > 0 {
		audience := make([]string, len(annotations.audience), s.allocator)
		for value, i in annotations.audience {
			audience[i] = strings.clone(value, s.allocator)
		}
		out.audience = audience
	}
	return out
}

// _normalize_object_fragment validates an object fragment and copies its
// compact representation into the server arena. Empty optional fragments stay
// empty. Schema parsing uses the caller's temporary allocator.
@(private)
_normalize_object_fragment :: proc(s: ^Server, fragment: string) -> (string, bool) {
	if fragment == "" { return "", true }
	value, parse_err := json.parse_string(fragment, parse_integers = true, allocator = context.temp_allocator)
	if parse_err != nil { return "", false }
	if _, is_object := value.(json.Object); !is_object { return "", false }
	encoded, marshal_err := json.marshal(value, allocator = context.temp_allocator)
	if marshal_err != nil { return "", false }
	return strings.clone(string(encoded), s.allocator), true
}

@(private)
_normalize_tool_definition :: proc(s: ^Server, defn: ToolDefinition) -> (ToolDefinition, bool) {
	out := defn
	out.name = _clone_string(s, defn.name)
	out.description = _clone_string(s, defn.description)
	out.title = _clone_string(s, defn.title)
	out.annotations.title = _clone_string(s, defn.annotations.title)

	ok: bool
	out.input_schema, ok = _normalize_object_fragment(s, defn.input_schema)
	if !ok || out.input_schema == "" { return ToolDefinition{}, false }
	out.output_schema, ok = _normalize_object_fragment(s, defn.output_schema)
	if !ok { return ToolDefinition{}, false }
	out.meta, ok = _normalize_object_fragment(s, defn.meta)
	if !ok { return ToolDefinition{}, false }
	return out, true
}

@(private)
_tool_handler_count :: proc(tool: Tool) -> int {
	count := 0
	if tool.simple_handler != nil { count += 1 }
	if tool.context_handler != nil { count += 1 }
	if tool.request_handler != nil { count += 1 }
	return count
}

// register_tool validates and deep-copies a tool into an explicit-api server.
register_tool :: proc(s: ^Server, tool: Tool) -> Registration_Error {
	if s == nil || !s.owns_config { return .Invalid_Lifecycle }
	if tool.defn.name == "" { return .Invalid_Definition }
	if _tool_handler_count(tool) != 1 { return .Invalid_Handler }
	for existing in s.tools {
		if existing.defn.name == tool.defn.name { return .Duplicate_Name }
	}

	defn, ok := _normalize_tool_definition(s, tool.defn)
	if !ok { return .Invalid_Schema }
	cloned := tool
	cloned.defn = defn
	append(&s.tools, cloned)
	return .None
}

@(private)
_clone_resource :: proc(s: ^Server, res: Resource_Def) -> (Resource_Def, bool) {
	out := res
	out.uri = _clone_string(s, res.uri)
	out.name = _clone_string(s, res.name)
	out.description = _clone_string(s, res.description)
	out.mime_type = _clone_string(s, res.mime_type)
	out.title = _clone_string(s, res.title)
	out.annotations = _clone_annotations(s, res.annotations)
	ok: bool
	out.meta, ok = _normalize_object_fragment(s, res.meta)
	if !ok { return Resource_Def{}, false }
	return out, true
}

// register_resource validates and deep-copies a resource definition.
register_resource :: proc(s: ^Server, res: Resource_Def) -> Registration_Error {
	if s == nil || !s.owns_config { return .Invalid_Lifecycle }
	if res.uri == "" || res.name == "" { return .Invalid_Definition }
	handlers := 0
	if res.simple_handler != nil { handlers += 1 }
	if res.context_handler != nil { handlers += 1 }
	if handlers != 1 { return .Invalid_Handler }
	for existing in s.resources {
		if existing.uri == res.uri { return .Duplicate_Name }
	}

	cloned, ok := _clone_resource(s, res)
	if !ok { return .Invalid_Schema }
	append(&s.resources, cloned)
	return .None
}

@(private)
_clone_prompt :: proc(s: ^Server, prompt: Prompt_Def) -> Prompt_Def {
	out := prompt
	out.name = _clone_string(s, prompt.name)
	out.description = _clone_string(s, prompt.description)
	if len(prompt.arguments) > 0 {
		arguments := make([]Prompt_Arg, len(prompt.arguments), s.allocator)
		for argument, i in prompt.arguments {
			arguments[i] = argument
			arguments[i].name = _clone_string(s, argument.name)
			arguments[i].description = _clone_string(s, argument.description)
		}
		out.arguments = arguments
	}
	return out
}

// register_prompt validates and deep-copies a prompt definition.
register_prompt :: proc(s: ^Server, prompt: Prompt_Def) -> Registration_Error {
	if s == nil || !s.owns_config { return .Invalid_Lifecycle }
	if prompt.name == "" { return .Invalid_Definition }
	handlers := 0
	if prompt.simple_handler != nil { handlers += 1 }
	if prompt.context_handler != nil { handlers += 1 }
	if handlers != 1 { return .Invalid_Handler }
	for existing in s.prompts {
		if existing.name == prompt.name { return .Duplicate_Name }
	}

	append(&s.prompts, _clone_prompt(s, prompt))
	return .None
}
