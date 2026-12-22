package liberate

import "core:strings"

// Types are handled as text, the way `-export-semantics` writes them. An empty string is an unknown type.

// Splits on commas outside of brackets.
split_list :: proc(s: string) -> []string {
	parts := make([dynamic]string)
	depth, start := 0, 0
	for i in 0 ..< len(s) {
		switch s[i] {
		case '(', '[', '{':
			depth += 1
		case ')', ']', '}':
			depth -= 1
		case ',':
			if depth == 0 {
				append(&parts, strings.trim_space(s[start:i]))
				start = i + 1
			}
		}
	}
	if last := strings.trim_space(s[start:]); last != "" {
		append(&parts, last)
	}
	return parts[:]
}

// Returns what follows the bracket closing the first one in `s`.
after_brackets :: proc(s: string) -> string {
	depth := 0
	for i in 0 ..< len(s) {
		switch s[i] {
		case '(', '[', '{':
			depth += 1
		case ')', ']', '}':
			depth -= 1
			if depth == 0 {
				return strings.trim_space(s[i + 1:])
			}
		}
	}
	return ""
}

// Replaces a named type by its definition. The name is kept when the definition isn't known or is ambiguous.
resolve_type :: proc(p: ^Program, type: string) -> string {
	t := strings.trim_space(type)
	for _ in 0 ..< 16 {
		t = strings.trim_space(strings.trim_prefix(t, "distinct "))
		if strings.has_prefix(t, "$") {
			return "" // generic
		}
		for i in 0 ..< len(t) {
			switch t[i] {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '.':
			case:
				return t
			}
		}
		if i := strings.last_index_byte(t, '.'); i >= 0 {
			t = t[i + 1:]
		}
		definition := p.types[t]
		if definition == "" || definition == t {
			return t
		}
		t = definition
	}
	return t
}

has_pointers :: proc(p: ^Program, type: string, depth := 0) -> bool {
	t := resolve_type(p, type)
	switch t {
	case "bool", "b8", "b16", "b32", "b64", "int", "uint", "rune", "typeid", "byte",
	     "i8", "i16", "i32", "i64", "i128", "u8", "u16", "u32", "u64", "u128",
	     "i16le", "i32le", "i64le", "i128le", "u16le", "u32le", "u64le", "u128le",
	     "i16be", "i32be", "i64be", "i128be", "u16be", "u32be", "u64be", "u128be",
	     "f16", "f32", "f64", "f16le", "f32le", "f64le", "f16be", "f32be", "f64be",
	     "complex32", "complex64", "complex128", "quaternion64", "quaternion128", "quaternion256":
		return false
	}
	if depth > 16 {
		return true
	}
	for prefix in ([]string{"enum", "bit_set[", "bit_field", "matrix[", "proc(", "proc \"", "untyped "}) {
		if strings.has_prefix(t, prefix) {
			return false
		}
	}
	if strings.has_prefix(t, "struct {") || strings.has_prefix(t, "union {") {
		for part in split_list(t[strings.index_byte(t, '{') + 1:len(t) - 1]) {
			part_type := part
			if t[0] == 's' {
				part_type = part[strings.index_byte(part, ':') + 1:]
			}
			if has_pointers(p, part_type, depth + 1) {
				return true
			}
		}
		return false
	}
	if is_inline_array(t) {
		return has_pointers(p, after_brackets(t), depth + 1)
	}
	return true
}

// Whether the elements are stored directly in the value.
is_inline_array :: proc(t: string) -> bool {
	return strings.has_prefix(t, "[") && !strings.has_prefix(t, "[]") && !strings.has_prefix(t, "[^]") &&
	       !strings.has_prefix(t, "[dynamic]")
}

// Whether the value allocates on its own when it grows.
is_growing :: proc(p: ^Program, type: string) -> bool {
	t := resolve_type(p, type)
	return strings.has_prefix(t, "[dynamic]") || strings.has_prefix(t, "map[")
}

element_type :: proc(p: ^Program, type: string) -> string {
	t := resolve_type(p, type)
	if strings.has_prefix(t, "^") {
		t = resolve_type(p, t[1:])
	}
	if t == "string" || t == "cstring" {
		return "u8"
	}
	if strings.has_prefix(t, "[") || strings.has_prefix(t, "map[") || strings.has_prefix(t, "matrix[") {
		return after_brackets(t)
	}
	return ""
}

// Result types of a procedure type, `ok` is false when `type` isn't one.
result_types :: proc(p: ^Program, type: string) -> (types: []string, ok: bool) {
	t := resolve_type(p, type)
	if !strings.has_prefix(t, "proc") {
		return nil, false
	}
	open := strings.index_byte(t, '(')
	if open < 0 {
		return nil, false
	}
	t = after_brackets(t[open:])
	if !strings.has_prefix(t, "->") {
		return nil, true
	}
	t = strings.trim_space(t[2:])
	if strings.has_prefix(t, "(") && after_brackets(t) == "" {
		return split_list(t[1:len(t) - 1]), true
	}
	types = make([]string, 1)
	types[0] = t
	return types, true
}
