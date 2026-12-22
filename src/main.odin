/*
Checks lifetimes of arenas in Odin programs.

Based on He et al.: When Lifetimes Liberate: A Type System for Arenas with Higher-Order Reachability Tracking.
*/
package liberate

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import tool_format "core:odin/tool-format"
import "core:os"
import "core:slice"
import "core:strings"

USAGE :: `Usage: liberate <package directory or .odin file> [-annotations:<file>]... [odin check flags]

Exit codes:
	0  no problems found
	1  errors found
	2  no errors, but some code could not be verified
	3  the check could not run`

Diagnostic_Kind :: enum {
	Error,
	Unverified,
}

Diagnostic :: struct {
	kind: Diagnostic_Kind,
	pos:  tokenizer.Pos,
	text: string,
}

Procedure :: struct {
	exported:    ^tool_format.Exported_File,
	file:        ^ast.File,
	lit:         ^ast.Proc_Lit,
	summary:     Annotation, // inferred, it only grows
	is_used:     bool, // `summary` was already read by a caller
	pass:        int, // the last one which checked it
	diagnostics: [dynamic]Diagnostic, // of the last pass
}

Program :: struct {
	semantics:   tool_format.Semantics,
	files:       map[string]^ast.File, // by full path, filled lazily
	types:       map[string]string, // definitions of named types, empty when ambiguous
	type_decls:  map[string]^tool_format.Entity, // of the same types
	annotations: map[string]Annotation,
	odin_root:   string,
	main:        ^ast.Proc_Lit, // nil when the checked package has none
	procs:       map[^ast.Proc_Lit]^Procedure, // those with a body in the checked package
	paths:       strings.Intern,
	pass:        int,
	is_stale:    bool, // a summary has grown after it was used
	allocator:   mem.Allocator, // of everything above
}

main :: proc() {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		os.exit(3)
	}
	context.allocator = virtual.arena_allocator(&arena)

	target := ""
	flags, annotation_files: [dynamic]string
	for arg in os.args[1:] {
		if strings.has_prefix(arg, "-annotations:") {
			append(&annotation_files, arg[len("-annotations:"):])
		} else if strings.has_prefix(arg, "-") {
			append(&flags, arg)
		} else if target == "" {
			target = arg
		} else {
			fmt.eprintln(USAGE)
			os.exit(3)
		}
	}
	if target == "" {
		fmt.eprintln(USAGE)
		os.exit(3)
	}

	diagnostics, ok := check(target, annotation_files[:], flags[:])
	if !ok {
		os.exit(3)
	}

	counts: [Diagnostic_Kind]int
	for d in diagnostics {
		counts[d.kind] += 1
		label := "Error" if d.kind == .Error else "Unverified"
		fmt.printfln("%s(%d:%d) %s: %s", d.pos.file, d.pos.line, d.pos.column, label, d.text)
	}
	fmt.printfln("%d errors, %d unverified", counts[.Error], counts[.Unverified])
	os.exit(1 if counts[.Error] > 0 else 2 if counts[.Unverified] > 0 else 0)
}

// Everything is allocated with `context.allocator` and never freed. Prints why when it fails.
check :: proc(target: string, annotation_files, flags: []string) -> (diagnostics: []Diagnostic, ok: bool) {
	program := Program {
		files     = make(map[string]^ast.File),
		procs     = make(map[^ast.Proc_Lit]^Procedure),
		allocator = context.allocator,
	}
	p := &program
	strings.intern_init(&p.paths)

	parse_annotations(&p.annotations, "core.txt", #load("../annotations/core.txt", string)) or_return
	for name in annotation_files {
		text, err := os.read_entire_file(name, context.allocator)
		if err != nil {
			fmt.eprintfln("Cannot read %s: %v", name, err)
			return nil, false
		}
		parse_annotations(&p.annotations, name, string(text)) or_return
	}

	run_odin :: proc(command: []string) -> (stdout: string, ok: bool) {
		state, out, err_out, err := os.process_exec({command = command}, context.allocator)
		if err != nil {
			fmt.eprintfln("Cannot run odin: %v", err)
			return "", false
		}
		if !state.success || state.exit_code != 0 {
			fmt.eprint(string(out))
			fmt.eprint(string(err_out))
			return "", false
		}
		return string(out), true
	}

	root := run_odin({"odin", "root"}) or_return
	p.odin_root = strings.trim_right(strings.trim_space(root), "/\\")

	semantics_file, temp_err := os.create_temp_file("", "liberate-*.cbor")
	if temp_err != nil {
		fmt.eprintfln("Cannot create a temporary file: %v", temp_err)
		return nil, false
	}
	semantics_path := strings.clone(os.name(semantics_file))
	os.close(semantics_file)
	defer os.remove(semantics_path)

	command: [dynamic]string
	append(&command, "odin", "check", target, "-no-entry-point", "-export-semantics:cbor")
	append(&command, fmt.aprintf("-export-semantics-file:%s", semantics_path))
	if strings.has_suffix(target, ".odin") {
		append(&command, "-file")
	}
	append(&command, ..flags)
	run_odin(command[:]) or_return

	data, read_err := os.read_entire_file(semantics_path, context.allocator)
	if read_err != nil {
		fmt.eprintfln("Cannot read %s: %v", semantics_path, read_err)
		return nil, false
	}
	if err := tool_format.unmarshal_semantics(data, &p.semantics); err != nil {
		fmt.eprintfln("Cannot decode the output of `odin check -export-semantics`: %v", err)
		return nil, false
	}

	for &entity in p.semantics.entities {
		if entity.kind != .Type || entity.type < 0 {
			continue
		}
		definition := p.semantics.types[entity.type]
		if strings.has_prefix(definition, "struct ") && strings.has_suffix(definition, " fields...}") {
			// Types of fields aren't exported when there are many of them.
			full := strings.builder_make()
			strings.write_string(&full, definition[:strings.index_byte(definition, '{') + 1])
			for field in entity.fields {
				fmt.sbprintf(&full, "%s: , ", field.name)
			}
			strings.write_string(&full, "}")
			definition = strings.to_string(full)
		}
		if old, found := p.types[entity.name]; found && old != definition {
			definition = ""
		}
		p.types[entity.name] = definition
		p.type_decls[entity.name] = &entity
	}
	// Nearly every allocating procedure returns it, but it's exported only when the checked code uses its name.
	if "Allocator_Error" not_in p.types {
		p.types["Allocator_Error"] = "enum u8 {}"
	}

	if "Context" not_in p.types {
		p.types["Context"] = CONTEXT_TYPE // the same, `context` has no type name
	}

	procs: [dynamic]^Procedure
	for &exported in p.semantics.exported {
		file := load_file(p, p.semantics.files[exported.file])
		if file == nil {
			return nil, false
		}
		Collector :: struct {
			exported: ^tool_format.Exported_File,
			procs:    [dynamic]^ast.Proc_Lit,
		}
		collector := Collector{exported = &exported}
		visitor := ast.Visitor {
			visit = proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
				if node == nil {
					return nil
				}
				collector := (^Collector)(v.data)
				if is_inactive(collector.exported, node.pos.offset) {
					return nil
				}
				if lit, is_proc := node.derived.(^ast.Proc_Lit); is_proc && lit.body != nil {
					append(&collector.procs, lit)
				}
				return v
			},
			data = &collector,
		}
		for decl in file.decls {
			ast.walk(&visitor, decl)
			if value_decl, is_value := decl.derived_stmt.(^ast.Value_Decl); is_value && len(value_decl.values) == 1 {
				if source_text(file, value_decl.names[0]) == "main" {
					p.main, _ = value_decl.values[0].derived_expr.(^ast.Proc_Lit)
				}
			}
		}
		for lit in collector.procs {
			procedure := new_clone(Procedure{exported = &exported, file = file, lit = lit})
			p.procs[lit] = procedure
			append(&procs, procedure)
		}
	}

	// Callees are checked before their callers, so only recursion needs more passes.
	for p.pass == 0 || p.is_stale {
		p.pass += 1
		p.is_stale = false
		for procedure in procs {
			check_proc(p, procedure)
		}
	}

	all: [dynamic]Diagnostic
	for procedure in procs {
		append(&all, ..procedure.diagnostics[:])
	}
	slice.stable_sort_by(all[:], proc(a, b: Diagnostic) -> bool {
		return a.pos.file < b.pos.file || a.pos.file == b.pos.file && a.pos.offset < b.pos.offset
	})
	return all[:], true
}

is_inactive :: proc(exported: ^tool_format.Exported_File, offset: int) -> bool {
	for i := 0; i + 1 < len(exported.inactive); i += 2 {
		if int(exported.inactive[i]) <= offset && offset < int(exported.inactive[i + 1]) {
			return true
		}
	}
	return false
}

// Returns nil when the file can't be parsed.
load_file :: proc(p: ^Program, path: string) -> ^ast.File {
	if file, found := p.files[path]; found {
		return file
	}
	context.allocator = p.allocator // the file outlives the caller's arena
	p.files[path] = nil
	src, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("Cannot read %s: %v", path, err)
		return nil
	}
	file := ast.new(ast.File, {file = path}, tokenizer.Pos{file = path, offset = len(src)})
	file.fullpath = path
	file.src = string(src)
	odin_parser := parser.default_parser()
	if !parser.parse_file(&odin_parser, file) || file.syntax_error_count > 0 {
		return nil
	}
	p.files[path] = file
	return file
}
