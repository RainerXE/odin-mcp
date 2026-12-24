// validation.odin — Bounded JSON Schema validation for tool inputs and outputs.
package mcp

import "base:runtime"
import "core:encoding/json"
import "core:fmt"

DEFAULT_VALIDATION_MAX_DEPTH :: 32
DEFAULT_VALIDATION_MAX_NODES :: 4096

Validation_Options :: struct {
    max_depth: int,
    max_nodes: int,
}

Validation_Result :: struct {
    valid:   bool,
    path:    string,
    message: string,
}

// validate_json_fragment parses a schema and validates value. Dynamic error
// paths are allocated with allocator; static messages are borrowed constants.
validate_json_fragment :: proc(schema_json: string, value: json.Value, allocator: runtime.Allocator, options: Validation_Options = {}) -> Validation_Result {
	schema, parse_err := json.parse_string(schema_json, parse_integers = true, allocator = allocator)
	if parse_err != nil {
		return Validation_Result{valid = false, path = "$", message = "invalid schema JSON"}
	}
	return validate_json(schema, value, allocator, options)
}

// validate_json supports object schemas with type, required, properties,
// additionalProperties, items, enum, and const. Arrays and objects are
// traversed recursively with configurable depth and node limits.
validate_json :: proc(schema: json.Value, value: json.Value, allocator: runtime.Allocator, options: Validation_Options = {}) -> Validation_Result {
	normalized := options
	if normalized.max_depth <= 0 { normalized.max_depth = DEFAULT_VALIDATION_MAX_DEPTH }
	if normalized.max_nodes <= 0 { normalized.max_nodes = DEFAULT_VALIDATION_MAX_NODES }
	validator := _Validator{allocator = allocator, options = normalized}
	return _validate_value(&validator, schema, value, "$", 0)
}

@(private)
_Validator :: struct {
	allocator: runtime.Allocator,
	options:   Validation_Options,
	nodes:     int,
}

@(private)
_validation_error :: proc(path: string, message: string) -> Validation_Result {
	return Validation_Result{valid = false, path = path, message = message}
}

@(private)
_join_path :: proc(allocator: runtime.Allocator, path: string, key: string) -> string {
	if path == "$" { return fmt.aprintf("$.%s", key, allocator = allocator) }
	return fmt.aprintf("%s.%s", path, key, allocator = allocator)
}

@(private)
_index_path :: proc(allocator: runtime.Allocator, path: string, index: int) -> string {
	return fmt.aprintf("%s[%d]", path, index, allocator = allocator)
}

@(private)
_validate_value :: proc(v: ^_Validator, schema: json.Value, value: json.Value, path: string, depth: int) -> Validation_Result {
	if depth > v.options.max_depth { return _validation_error(path, "maximum validation depth exceeded") }
	v.nodes += 1
	if v.nodes > v.options.max_nodes { return _validation_error(path, "maximum validation node count exceeded") }

	schema_obj, schema_ok := schema.(json.Object)
	if !schema_ok { return _validation_error(path, "schema must be an object") }

	if const_value, has_const := schema_obj["const"]; has_const {
		if !_json_equal(const_value, value) { return _validation_error(path, "value does not match const") }
	}
	if enum_value, has_enum := schema_obj["enum"]; has_enum {
		enum_values, enum_ok := enum_value.(json.Array)
		if !enum_ok { return _validation_error(path, "enum constraint must be an array") }
		matched := false
		for candidate in enum_values {
			if _json_equal(candidate, value) {
				matched = true
				break
			}
		}
		if !matched { return _validation_error(path, "value is not in enum") }
	}
	if type_value, has_type := schema_obj["type"]; has_type {
		matches, valid_schema := _json_type_matches(type_value, value)
		if !valid_schema { return _validation_error(path, "invalid type constraint") }
		if !matches { return _validation_error(path, "value does not match type constraint") }
	}

	if obj, is_object := value.(json.Object); is_object {
		return _validate_object(v, schema_obj, obj, path, depth)
	}
	if array, is_array := value.(json.Array); is_array {
		return _validate_array(v, schema_obj, array, path, depth)
	}
	return Validation_Result{valid = true}
}

@(private)
_validate_object :: proc(v: ^_Validator, schema: json.Object, value: json.Object, path: string, depth: int) -> Validation_Result {
	properties: json.Object
	has_properties := false
	if properties_value, ok := schema["properties"]; ok {
		properties, has_properties = properties_value.(json.Object)
		if !has_properties { return _validation_error(path, "properties constraint must be an object") }
	}

	if required_value, has_required := schema["required"]; has_required {
		required, required_ok := required_value.(json.Array)
		if !required_ok { return _validation_error(path, "required constraint must be an array") }
		for entry in required {
			name, name_ok := entry.(json.String)
			if !name_ok { return _validation_error(path, "required entries must be strings") }
			if !(string(name) in value) {
				return _validation_error(_join_path(v.allocator, path, string(name)), "required property is missing")
			}
		}
	}

	if has_properties {
		for name, property_schema in properties {
			if property_value, present := value[name]; present {
				result := _validate_value(v, property_schema, property_value, _join_path(v.allocator, path, name), depth + 1)
				if !result.valid { return result }
			}
		}
	}

	if additional_value, has_additional := schema["additionalProperties"]; has_additional {
		switch additional in additional_value {
		case json.Boolean:
			if !bool(additional) {
				for name in value {
					if !has_properties || !(name in properties) {
						return _validation_error(_join_path(v.allocator, path, name), "additional property is not allowed")
					}
				}
			}
		case json.Object:
			for name, property_value in value {
				if has_properties && name in properties { continue }
				result := _validate_value(v, additional_value, property_value, _join_path(v.allocator, path, name), depth + 1)
				if !result.valid { return result }
			}
		case json.Null, json.Integer, json.Float, json.String, json.Array:
			return _validation_error(path, "additionalProperties must be a boolean or object")
		}
	}
	return Validation_Result{valid = true}
}

@(private)
_validate_array :: proc(v: ^_Validator, schema: json.Object, value: json.Array, path: string, depth: int) -> Validation_Result {
	items_value, has_items := schema["items"]
	if !has_items { return Validation_Result{valid = true} }
	if _, items_ok := items_value.(json.Object); !items_ok {
		return _validation_error(path, "items constraint must be an object")
	}
	for item, i in value {
		result := _validate_value(v, items_value, item, _index_path(v.allocator, path, i), depth + 1)
		if !result.valid { return result }
	}
	return Validation_Result{valid = true}
}

@(private)
_known_type :: proc(name: string) -> bool {
	switch name {
	case "object", "array", "string", "number", "integer", "boolean", "null":
		return true
	}
	return false
}

@(private)
_json_type_name_matches :: proc(name: string, value: json.Value) -> bool {
	switch name {
	case "object":
		_, ok := value.(json.Object)
		return ok
	case "array":
		_, ok := value.(json.Array)
		return ok
	case "string":
		_, ok := value.(json.String)
		return ok
	case "number":
		switch typed in value {
		case json.Integer, json.Float: return true
		case json.Null, json.Boolean, json.String, json.Array, json.Object: return false
		}
	case "integer":
		switch typed in value {
		case json.Integer:
			return true
		case json.Float:
			// Handler dispatch represents JSON numbers as floats. Accept only
			// mathematically integral, i64-representable values.
			if typed < f64(min(i64)) || typed >= f64(max(i64)) { return false }
			return typed == f64(i64(typed))
		case json.Null, json.Boolean, json.String, json.Array, json.Object:
			return false
		}
	case "boolean":
		_, ok := value.(json.Boolean)
		return ok
	case "null":
		_, ok := value.(json.Null)
		return ok
	}
	return false
}

@(private)
_json_type_matches :: proc(constraint: json.Value, value: json.Value) -> (matches: bool, valid_schema: bool) {
	switch typed in constraint {
	case json.String:
		name := string(typed)
		return _json_type_name_matches(name, value), _known_type(name)
	case json.Array:
		if len(typed) == 0 { return false, false }
		for entry in typed {
			name, ok := entry.(json.String)
			if !ok || !_known_type(string(name)) { return false, false }
			if _json_type_name_matches(string(name), value) { return true, true }
		}
		return false, true
	case json.Null, json.Boolean, json.Integer, json.Float, json.Object:
		return false, false
	}
	return false, false
}

@(private)
_json_equal :: proc(a: json.Value, b: json.Value) -> bool {
	switch av in a {
	case json.Null:
		_, ok := b.(json.Null)
		return ok
	case json.Integer:
		switch bv in b {
		case json.Integer: return av == bv
		case json.Float:   return f64(av) == bv
		case json.Null, json.Boolean, json.String, json.Array, json.Object: return false
		}
	case json.Float:
		switch bv in b {
		case json.Integer: return av == f64(bv)
		case json.Float:   return av == bv
		case json.Null, json.Boolean, json.String, json.Array, json.Object: return false
		}
	case json.Boolean:
		bv, ok := b.(json.Boolean)
		return ok && av == bv
	case json.String:
		bv, ok := b.(json.String)
		return ok && av == bv
	case json.Array:
		bv, ok := b.(json.Array)
		if !ok || len(av) != len(bv) { return false }
		for item, i in av {
			if !_json_equal(item, bv[i]) { return false }
		}
		return true
	case json.Object:
		bv, ok := b.(json.Object)
		if !ok || len(av) != len(bv) { return false }
		for key, value in av {
			other, present := bv[key]
			if !present || !_json_equal(value, other) { return false }
		}
		return true
	}
	return false
}
