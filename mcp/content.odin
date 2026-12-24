// content.odin — Optional metadata and MCP tool content blocks.
package mcp

// Optional_Bool preserves the difference between an omitted annotation and an
// explicit false. The zero value emits nothing.
Optional_Bool :: struct {
    set:   bool,
    value: bool,
}

Optional_Number :: struct {
    set:   bool,
    value: f64,
}

Optional_Int :: struct {
    set:   bool,
    value: i64,
}

// Content_Annotations applies to content blocks and resources. Empty slices
// and unset optional values are omitted from the wire representation.
Content_Annotations :: struct {
    audience:      []string,
    priority:      Optional_Number,
    last_modified: string,
}

Resource_Content_Kind :: enum {
    Text,
    Blob,
}

Tool_Content_Kind :: enum {
    Text,
    Image,
    Audio,
    Resource_Link,
    Embedded_Resource,
}

// Tool_Content is a tagged content block. Fields unused by the selected kind
// are ignored. meta is an optional raw JSON object fragment.
Tool_Content :: struct {
    kind:          Tool_Content_Kind,
    text:          string,
    data:          string,
    mime_type:     string,
    uri:           string,
    name:          string,
    title:         string,
    description:   string,
    blob:          string,
    size:          Optional_Int,
    resource_kind: Resource_Content_Kind,
    annotations:   Content_Annotations,
    meta:          string,
}

text_content :: proc(text: string) -> Tool_Content {
    return Tool_Content{kind = .Text, text = text}
}

image_content :: proc(base64_data: string, mime_type: string) -> Tool_Content {
    return Tool_Content{kind = .Image, data = base64_data, mime_type = mime_type}
}

audio_content :: proc(base64_data: string, mime_type: string) -> Tool_Content {
    return Tool_Content{kind = .Audio, data = base64_data, mime_type = mime_type}
}

resource_link :: proc(uri: string, name: string) -> Tool_Content {
    return Tool_Content{kind = .Resource_Link, uri = uri, name = name}
}

embedded_text_resource :: proc(uri: string, text: string, mime_type: string = "text/plain") -> Tool_Content {
    return Tool_Content{
        kind = .Embedded_Resource,
        uri = uri,
        text = text,
        mime_type = mime_type,
        resource_kind = .Text,
    }
}

embedded_blob_resource :: proc(uri: string, base64_blob: string, mime_type: string) -> Tool_Content {
    return Tool_Content{
        kind = .Embedded_Resource,
        uri = uri,
        blob = base64_blob,
        mime_type = mime_type,
        resource_kind = .Blob,
    }
}
