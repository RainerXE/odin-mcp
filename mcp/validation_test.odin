package mcp

import "core:encoding/json"
import "core:testing"

@(private)
_validation_value :: proc(t: ^testing.T, payload: string) -> json.Value {
	value, err := json.parse_string(payload, parse_integers = true, allocator = context.temp_allocator)
	testing.expect_value(t, err, nil)
	return value
}

@(test)
validation_accepts_nested_schema_and_reports_field_paths :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	schema := `{
		"type":"object",
		"required":["name","tags"],
		"properties":{
			"name":{"type":"string","const":"odin"},
			"tags":{"type":"array","items":{"type":"string","enum":["a","b"]}},
			"count":{"type":["integer","null"]}
		},
		"additionalProperties":false
	}`

	valid := validate_json_fragment(schema, _validation_value(t, `{"name":"odin","tags":["a","b"],"count":2}`), context.temp_allocator)
	testing.expect(t, valid.valid, valid.message)

	missing := validate_json_fragment(schema, _validation_value(t, `{"name":"odin"}`), context.temp_allocator)
	testing.expect(t, !missing.valid)
	testing.expect_value(t, missing.path, "$.tags")

	wrong_const := validate_json_fragment(schema, _validation_value(t, `{"name":"other","tags":[]}`), context.temp_allocator)
	testing.expect(t, !wrong_const.valid)
	testing.expect_value(t, wrong_const.path, "$.name")

	wrong_item := validate_json_fragment(schema, _validation_value(t, `{"name":"odin","tags":["a","c"]}`), context.temp_allocator)
	testing.expect(t, !wrong_item.valid)
	testing.expect_value(t, wrong_item.path, "$.tags[1]")

	extra := validate_json_fragment(schema, _validation_value(t, `{"name":"odin","tags":[],"extra":true}`), context.temp_allocator)
	testing.expect(t, !extra.valid)
	testing.expect_value(t, extra.path, "$.extra")

	wrong_type := validate_json_fragment(schema, _validation_value(t, `{"name":"odin","tags":[],"count":"two"}`), context.temp_allocator)
	testing.expect(t, !wrong_type.valid)
	testing.expect_value(t, wrong_type.path, "$.count")
}

@(test)
validation_supports_additional_property_schemas :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	schema := `{"type":"object","properties":{"known":{"type":"string"}},"additionalProperties":{"type":"integer"}}`
	valid := validate_json_fragment(schema, _validation_value(t, `{"known":"yes","extra":2}`), context.temp_allocator)
	testing.expect(t, valid.valid, valid.message)
	invalid := validate_json_fragment(schema, _validation_value(t, `{"known":"yes","extra":"no"}`), context.temp_allocator)
	testing.expect(t, !invalid.valid)
	testing.expect_value(t, invalid.path, "$.extra")
}

@(test)
validation_enforces_depth_and_node_limits :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	schema := `{"type":"object","properties":{"x":{"type":"object","properties":{"y":{"type":"string"}}}}}`
	value := _validation_value(t, `{"x":{"y":"value"}}`)

	deep := validate_json_fragment(schema, value, context.temp_allocator, Validation_Options{max_depth = 1})
	testing.expect(t, !deep.valid)
	testing.expect_value(t, deep.message, "maximum validation depth exceeded")

	nodes := validate_json_fragment(schema, value, context.temp_allocator, Validation_Options{max_nodes = 1})
	testing.expect(t, !nodes.valid)
	testing.expect_value(t, nodes.message, "maximum validation node count exceeded")
}

@(test)
validation_compares_enum_and_const_json_values :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	schema := `{"type":"object","properties":{"value":{"enum":[1,{"x":true}],"const":1}}}`
	valid := validate_json_fragment(schema, _validation_value(t, `{"value":1.0}`), context.temp_allocator)
	testing.expect(t, valid.valid, valid.message)
	invalid := validate_json_fragment(schema, _validation_value(t, `{"value":{"x":true}}`), context.temp_allocator)
	testing.expect(t, !invalid.valid)
	testing.expect_value(t, invalid.path, "$.value")
}
