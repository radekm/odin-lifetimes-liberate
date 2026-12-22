package liberate

import "core:fmt"
import "core:strings"

// `name^^` has `derefs` = 2. The name `{}` is a source without pointers.
Path :: struct {
	name:   string,
	derefs: int,
}

Flow :: struct {
	dst: Path,
	src: Path,
}

Annotation :: struct {
	flows: [dynamic]Flow,
	frees: [dynamic]string, // parameters whose arena is released
}

// Later files override earlier ones.
parse_annotations :: proc(annotations: ^map[string]Annotation, file_name, text: string) -> (ok: bool) {
	parse_path :: proc(s: string) -> (path: Path, ok: bool) {
		path.name = strings.trim_right(strings.trim_space(s), "^")
		path.derefs = len(strings.trim_space(s)) - len(path.name)
		return path, path.name != "" && !strings.contains_any(path.name, " \t^<")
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
				append(&annotation.frees, strings.trim_space(item[len("free "):]))
				continue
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
