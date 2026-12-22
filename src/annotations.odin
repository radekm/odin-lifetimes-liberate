package liberate

import "core:fmt"
import "core:odin/tokenizer"
import "core:strings"

NO_POINTERS :: "{}"
OUTSIDE_NAME :: "{outside}" // memory not reached by parameters: globals and `context`

// A name of a parameter or result followed by any number of
//   `^`      dereference
//   `.field` field of a structure
//   `*`      any number of dereferences and fields, inferred only
// `&` at the beginning takes the address, `&p^.field` is a pointer to the field.
Path :: distinct string

split_path :: proc(path: Path) -> (name: string, operations: string, is_address: bool) {
	s := string(path)
	if strings.has_prefix(s, "&") {
		s, is_address = s[1:], true
	}
	start := 0
	if strings.has_prefix(s, "return.") && len(s) > 7 && '0' <= s[7] && s[7] <= '9' {
		start = 7 // the number belongs to the name
	}
	end := strings.index_any(s[start:], "^.*")
	if end < 0 {
		return s, "", is_address
	}
	return s[:start + end], s[start + end:], is_address
}

Flow :: struct {
	dst: Path,
	src: Path,
}

// The arena behind `path` is released at the end of the procedure.
Freed_Path :: struct {
	path: Path,
	sure: bool,
}

// Pointers from `path` get somewhere the checker doesn't understand.
Unverified_Path :: struct {
	path: Path,
	pos:  tokenizer.Pos,
	text: string,
}

// Written by hand or inferred from the body of the procedure.
Annotation :: struct {
	flows:      [dynamic]Flow,
	frees:      [dynamic]Freed_Path,
	unverified: [dynamic]Unverified_Path, // inferred only
}

// Later files override earlier ones.
parse_annotations :: proc(annotations: ^map[string]Annotation, file_name, text: string) -> (ok: bool) {
	parse_path :: proc(s: string) -> (path: Path, ok: bool) {
		path = Path(strings.trim_space(s))
		name, _, _ := split_path(path)
		return path, name != "" && !strings.contains_any(string(path), " \t<*")
	}

	ok = true
	text := text
	line_number := 0
	for full_line in strings.split_lines_iterator(&text) {
		line_number += 1
		line := full_line
		if i := strings.index_byte(line, '#'); i >= 0 {
			line = line[:i]
		}
		line = strings.trim_space(line)
		if line == "" {
			continue
		}
		name, rest := line, ""
		if i := strings.index_any(line, " \t"); i >= 0 {
			name, rest = line[:i], strings.trim_space(line[i:])
		}

		annotation: Annotation
		for rest != "" {
			item := rest
			if i := strings.index_byte(rest, ','); i >= 0 {
				item, rest = rest[:i], rest[i + 1:]
			} else {
				rest = ""
			}
			item = strings.trim_space(item)

			arrow := strings.index(item, "<-")
			if arrow < 0 && strings.has_prefix(item, "free ") {
				if path, path_ok := parse_path(item[len("free "):]); path_ok {
					append(&annotation.frees, Freed_Path{path, true})
					continue
				}
			}
			dst, dst_ok := parse_path(item[:max(arrow, 0)])
			src, src_ok := parse_path(item[arrow + 2:] if arrow >= 0 else "")
			if !dst_ok || !src_ok {
				fmt.eprintfln("%s(%d) Expected `dst <- src` or `free param`, got `%s`", file_name, line_number, item)
				ok = false
				continue
			}
			append(&annotation.flows, Flow{dst, src})
		}
		annotations[strings.clone(name)] = annotation
	}
	return
}
