// errors.odin — Tool error kinds, taxonomy, and JSON-RPC error codes.
package mcp

// Tool_Error_Kind gives MCP clients a machine-readable reason for a tool failure.
Tool_Error_Kind :: enum {
    None,            // success — not an error
    Invalid_Params,  // required field missing or wrong type  (-32602)
    Not_Found,       // tool, resource, or referenced object does not exist
    Conflict,        // object already exists / already in requested state
    Unavailable,     // backend, database, or dependency not ready
    Timeout,         // operation exceeded time limit
    Cancelled,       // explicitly cancelled by the client
    Internal,        // unexpected error inside the handler
}

// Error_Taxonomy separates host/protocol failures from input validation and
// unexpected implementation failures.
Error_Taxonomy :: enum {
    Internal,
    Protocol,
    Validation,
}

error_taxonomy_for_kind :: proc(k: Tool_Error_Kind) -> Error_Taxonomy {
	return .Validation if k == .Invalid_Params else .Internal
}

error_taxonomy_name :: proc(taxonomy: Error_Taxonomy) -> string {
	switch taxonomy {
	case .Internal:   return "internal"
	case .Protocol:   return "protocol"
	case .Validation: return "validation"
	}
	return "internal"
}

error_kind_name :: proc(k: Tool_Error_Kind) -> string {
	switch k {
	case .None:           return "none"
	case .Invalid_Params: return "invalid_params"
	case .Not_Found:      return "not_found"
	case .Conflict:       return "conflict"
	case .Unavailable:    return "unavailable"
	case .Timeout:        return "timeout"
	case .Cancelled:      return "cancelled"
	case .Internal:       return "internal"
	}
	return "internal"
}

// error_kind_to_rpc_code maps a Tool_Error_Kind to a JSON-RPC 2.0 error code.
error_kind_to_rpc_code :: proc(k: Tool_Error_Kind) -> int {
    switch k {
    case .Invalid_Params: return ERR_INVALID_PARAMS
    case .Not_Found:      return -32001
    case .Conflict:       return -32002
    case .Unavailable:    return -32003
    case .Timeout:        return -32004
    case .Cancelled:      return -32005
    case .None, .Internal: return ERR_INTERNAL_ERROR
    }
    return ERR_INTERNAL_ERROR
}

// Modern resource-not-found uses Invalid Params; legacy mappings are preserved.
error_kind_to_rpc_code_for_era :: proc(k: Tool_Error_Kind, era: Protocol_Era) -> int {
	if k == .Not_Found && era == .Modern { return ERR_INVALID_PARAMS }
	return error_kind_to_rpc_code(k)
}
