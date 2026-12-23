package liberate

import "core:odin/ast"
import tool_format "core:odin/tool-format"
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
		if i := strings.index_byte(t, '('); i > 0 && strings.has_suffix(t, ")") {
			// An instantiation such as `list.Node($T=int)`.
			if definition := p.pkg.types[t[strings.last_index_byte(t[:i], '.') + 1:]]; definition != "" {
				t = definition
				continue
			}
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
		definition := p.pkg.types[t]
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
	if fields, _, ok := struct_fields(p, t); ok {
		for field in fields {
			if has_pointers(p, field.type, depth + 1) {
				return true
			}
		}
		return false
	}
	if strings.has_prefix(t, "union {") {
		for variant in split_list(t[len("union {"):len(t) - 1]) {
			if has_pointers(p, variant, depth + 1) {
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

Struct_Field :: struct {
	name: string,
	type: string,
}

// `ok` is false when `type` isn't a structure or its definition isn't known.
struct_fields :: proc(p: ^Program, type: string) -> (fields: []Struct_Field, is_raw_union: bool, ok: bool) {
	t := resolve_type(p, type)
	open := strings.index_byte(t, '{')
	if open < 0 || !strings.has_prefix(t, "struct {") && !strings.has_prefix(t, "struct #") {
		return
	}
	parts := split_list(t[open + 1:len(t) - 1])
	fields = make([]Struct_Field, len(parts))
	for part, i in parts {
		colon := strings.index_byte(part, ':')
		fields[i] = {strings.trim_space(part[:max(colon, 0)]), strings.trim_space(part[colon + 1:])}
	}
	return fields, strings.contains(t[:open], "#raw_union"), true
}

// Fields with `using` or `#subtype`. Only structures declared at file scope are supported, others have none.
using_fields :: proc(p: ^Program, type: string) -> []Struct_Field {
	name := strings.trim_space(type)
	if i := strings.index_byte(name, '('); i > 0 {
		name = name[:i]
	}
	name = name[strings.last_index_byte(name, '.') + 1:]
	entity := p.pkg.type_decls[name]
	if entity == nil || p.pkg.types[name] == "" {
		return nil
	}
	return declared_using_fields(p, entity)
}

// Like `using_fields` for the declaration of the type.
declared_using_fields :: proc(p: ^Program, entity: ^tool_format.Entity) -> []Struct_Field {
	if entity.file < 0 {
		return nil
	}
	file := load_file(p, p.semantics.files[entity.file])
	if file == nil {
		return nil
	}
	fields: [dynamic]Struct_Field
	for decl in file.decls {
		value_decl := decl.derived_stmt.(^ast.Value_Decl) or_continue
		if len(value_decl.values) != 1 || value_decl.names[0].pos.offset != entity.offset {
			continue
		}
		struct_type := value_decl.values[0].derived_expr.(^ast.Struct_Type) or_continue
		for field in struct_type.fields.list {
			if field.flags & {.Using, .Subtype} == {} {
				continue
			}
			for field_name in field.names {
				append(&fields, Struct_Field{source_text(file, field_name), source_text(file, field.type)})
			}
		}
	}
	return fields[:]
}

// Whether a structure or a pointer to it has the field `name` or can be used as the structure `target`.
provides :: proc(p: ^Program, type, name, target: string, depth := 0) -> bool {
	t := strings.trim_prefix(strings.trim_space(type), "^")
	if target != "" && same_fields(p, t, target) {
		return true
	}
	fields, _, _ := struct_fields(p, t)
	for field in fields {
		if name != "" && field.name == name {
			return true
		}
	}
	if depth < 8 {
		for field in using_fields(p, t) {
			if provides(p, field.type, name, target, depth + 1) {
				return true
			}
		}
	}
	return false
}

// Whether memory of `a` may be accessed as `b` without mixing up fields.
same_fields :: proc(p: ^Program, a, b: string) -> bool {
	base_name :: proc(type: string) -> string {
		name := strings.trim_space(type)
		if i := strings.index_byte(name, '('); i > 0 {
			name = name[:i]
		}
		return name[strings.last_index_byte(name, '.') + 1:]
	}
	resolved := resolve_type(p, a)
	return a != "" && b != "" && (base_name(a) == base_name(b) || resolved != "" && resolved == resolve_type(p, b))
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
