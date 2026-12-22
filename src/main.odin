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
import "core:path/filepath"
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

// Dependencies with more flows are considered not understood. Without the limit inference takes minutes when a program
// uses packages with big recursive procedures such as `core:odin/parser`.
MAX_DEPENDENCY_FLOWS :: 100

Procedure :: struct {
	exported:       ^tool_format.Exported_File,
	file:           ^ast.File,
	lit:            ^ast.Proc_Lit,
	pkg:            ^Package,
	summary:        Annotation, // inferred, it only grows
	id:             int, // index in `Program.proc_list`
	users:          map[int]struct{}, // ids of those which read `summary`
	is_current:     bool, // no summary it has read has grown since it was checked
	is_dependency:  bool, // it's from another package, only its first problem is remembered
	is_too_complex: bool, // `MAX_DEPENDENCY_FLOWS` was exceeded
	pass:           int, // the last one which visited it
	diagnostics:    [dynamic]Diagnostic, // of the last check, empty for dependencies
}

// Types by their names without packages, the way they are exported.
Package :: struct {
	types:      map[string]string, // definitions, empty when ambiguous
	type_decls: map[string]^tool_format.Entity,
}

Declaration :: struct {
	file:   int,
	offset: int,
}

Program :: struct {
	semantics:   tool_format.Semantics,
	files:       map[string]^ast.File, // by full path, filled lazily
	packages:    map[string]^Package, // by directory, filled lazily
	all_types:   Package, // of the whole program
	pkg:         ^Package, // of the procedure being checked
	annotations: map[string]Annotation,
	odin_root:   string,
	main:        ^ast.Proc_Lit, // nil when the checked package has none
	procs:       map[^ast.Proc_Lit]^Procedure, // all from the checked package and called ones from others
	proc_list:   [dynamic]^Procedure, // the same
	proc_lits:   map[Declaration]^ast.Proc_Lit, // of called procedures, nil when not found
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
		packages  = make(map[string]^Package),
		procs     = make(map[^ast.Proc_Lit]^Procedure),
		proc_list = make([dynamic]^Procedure),
		proc_lits = make(map[Declaration]^ast.Proc_Lit),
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

	// Links in the path would hide that a file belongs to a collection.
	target_path, path_err := os.get_absolute_path(target, context.allocator)
	if path_err != nil {
		fmt.eprintfln("Cannot find %s: %v", target, path_err)
		return nil, false
	}

	collections: map[string]string
	for name in ([]string{"base", "core", "vendor", "shared"}) {
		collections[name] = strings.concatenate({p.odin_root, "/", name})
	}
	for flag in flags {
		if equals := strings.index_byte(flag, '='); equals >= 0 && strings.has_prefix(flag, "-collection:") {
			collections[flag[len("-collection:"):equals]] = flag[equals + 1:]
		}
	}

	// Semantics are exported only for listed files. Those excluded from the build are ignored by `odin`, so it's enough
	// to list everything in imported directories.
	files: [dynamic]string
	directories: map[string]struct{}
	add_directory :: proc(files: ^[dynamic]string, directories: ^map[string]struct{}, path: string) {
		if path in directories {
			return
		}
		directories[path] = {}
		entries, _ := os.read_all_directory_by_path(path, context.allocator)
		for entry in entries {
			if strings.has_suffix(entry.name, ".odin") {
				append(files, strings.concatenate({path, "/", entry.name}))
			}
		}
	}
	is_file := strings.has_suffix(target_path, ".odin")
	if is_file {
		append(&files, target_path)
	} else {
		add_directory(&files, &directories, target_path)
	}
	target_files: map[string]struct{}
	for file in files {
		target_files[file] = {}
	}
	add_directory(&files, &directories, strings.concatenate({p.odin_root, "/base/runtime"})) // imported implicitly
	for i := 0; i < len(files); i += 1 {
		text, err := os.read_entire_file(files[i], context.allocator)
		if err != nil {
			continue // `odin` reports it when it's needed
		}
		rest := string(text)
		for line in strings.split_lines_iterator(&rest) {
			start := strings.index_any(line, "\"`")
			if start < 0 || !strings.has_prefix(strings.trim_space(line), "import") {
				continue
			}
			path := line[start + 1:]
			path = path[:max(strings.index_byte(path, line[start]), 0)]
			directory := filepath.dir(files[i])
			if colon := strings.index_byte(path, ':'); colon >= 0 {
				directory, path = collections[path[:colon]], path[colon + 1:]
			}
			if directory == "" || path == "" {
				continue
			}
			if joined, join_err := filepath.join({directory, path}, context.allocator); join_err == nil {
				add_directory(&files, &directories, joined)
			}
		}
	}

	semantics_file, temp_err := os.create_temp_file("", "liberate-*.cbor")
	if temp_err != nil {
		fmt.eprintfln("Cannot create a temporary file: %v", temp_err)
		return nil, false
	}
	semantics_path := strings.clone(os.name(semantics_file))
	os.close(semantics_file)
	defer os.remove(semantics_path)

	command: [dynamic]string
	append(&command, "odin", "check", target_path, "-no-entry-point", "-export-semantics:cbor")
	append(&command, fmt.aprintf("-export-semantics-file:%s", semantics_path))
	for file in files {
		append(&command, strings.concatenate({"-export-semantics-for:", file}))
	}
	if is_file {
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
		add_type(p, &p.all_types, &entity)
	}

	exported_count := 0
	for &exported, i in p.semantics.exported {
		path := p.semantics.files[exported.file]
		if path not_in target_files {
			continue
		}
		exported_count += 1
		file := load_file(p, path)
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
			add_procedure(p, i, lit, is_dependency = false)
		}
	}

	if exported_count == 0 {
		fmt.eprintfln("Semantics of %s weren't exported", target)
		return nil, false
	}
	target_count := len(p.proc_list)

	// Callees are checked before their callers, so only recursion needs more passes.
	for p.pass == 0 || p.is_stale {
		p.pass += 1
		p.is_stale = false
		for i := 0; i < len(p.proc_list); i += 1 { // it grows
			check_proc(p, p.proc_list[i])
		}
	}

	all: [dynamic]Diagnostic
	for procedure in p.proc_list[:target_count] {
		append(&all, ..procedure.diagnostics[:])
	}
	slice.stable_sort_by(all[:], proc(a, b: Diagnostic) -> bool {
		return a.pos.file < b.pos.file || a.pos.file == b.pos.file && a.pos.offset < b.pos.offset
	})
	return all[:], true
}

add_type :: proc(p: ^Program, pkg: ^Package, entity: ^tool_format.Entity) {
	if entity.kind != .Type || entity.type < 0 {
		return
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
	if old, found := pkg.types[entity.name]; found && old != definition {
		definition = ""
	}
	pkg.types[entity.name] = definition
	pkg.type_decls[entity.name] = entity
}

// `file` is an index into `Semantics.exported`, it must be already loaded.
add_procedure :: proc(p: ^Program, file: int, lit: ^ast.Proc_Lit, is_dependency: bool) {
	context.allocator = p.allocator
	exported := &p.semantics.exported[file]
	path := p.semantics.files[exported.file]
	directory := filepath.dir(path)
	pkg := p.packages[directory]
	if pkg == nil {
		// Types named in the package come first, others are used only when their name is unique.
		pkg = new(Package)
		p.packages[directory] = pkg
		for other in p.semantics.exported {
			if filepath.dir(p.semantics.files[other.file]) != directory {
				continue
			}
			for idents in ([][]i32{other.uses, other.definitions}) {
				for i := 1; i < len(idents); i += 2 {
					add_type(p, pkg, &p.semantics.entities[idents[i]])
				}
			}
		}
		for name, definition in p.all_types.types {
			if name not_in pkg.types {
				pkg.types[name] = definition
				pkg.type_decls[name] = p.all_types.type_decls[name]
			}
		}
	}
	procedure := new_clone(Procedure {
		exported      = exported,
		file          = p.files[path],
		lit           = lit,
		pkg           = pkg,
		is_dependency = is_dependency,
		id            = len(p.proc_list),
		users         = make(map[int]struct{}),
	})
	p.procs[lit] = procedure
	append(&p.proc_list, procedure)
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
