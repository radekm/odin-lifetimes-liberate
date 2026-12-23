package liberate

import "core:fmt"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/tokenizer"
import tool_format "core:odin/tool-format"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

// A pointer. Only the outermost field is distinguished, both here and in `target`.
Ref :: struct {
	field:  string, // where in a structure it's stored, empty when it's not in a structure or not known
	var:    int, // index of the variable whose memory it points to, memory allocated from an arena belongs to the arena
	target: string, // the field it points to, empty for the whole variable
}

// A set used as a place is made of pointers to the place, their `field` is empty.
Set :: [dynamic]Ref

// Stands for all memory which outlives the procedure and isn't reached by parameters: globals.
OUTSIDE :: 0

// Fields of `context` which can contain pointers. `context` is a parameter passed by value. Its changes last until the
// end of the block, so every change makes a new variable and what `context` contains depends only on the place in code.
CONTEXT_FIELDS :: [?]string{"allocator", "temp_allocator", "logger", "random_generator", "user_ptr", "_internal"}
CONTEXT_TYPE :: "struct {allocator: Allocator, temp_allocator: Allocator, assertion_failure_proc: Assertion_Failure_Proc, logger: Logger, random_generator: Random_Generator, user_ptr: rawptr, user_index: int, _internal: rawptr}"

// `Ref.target` of memory in `OUTSIDE` returned by procedures which aren't understood. It may live shorter.
UNKNOWN :: "?"

// Memory behind this many dereferences of a parameter and more is considered the same, including its fields.
PARAM_DEPTH :: 3

// The block of everything which outlives the procedure, the parent of `BODY_BLOCK`.
OUTSIDE_BLOCK :: 0
BODY_BLOCK :: 1

Var :: struct {
	name:              string,
	type:              string,
	block:             int, // the variable must not point to memory released at the end of blocks inside of this one
	death:             int, // the block whose end releases memory of the variable
	reach:             Set, // pointers stored in its memory
	temporary:         [dynamic]Temporary, // pointers which are always replaced, they aren't in `reach`
	arenas:            [dynamic]string, // fields with memory of allocators, empty for the whole variable
	source:            Path, // how the caller gets a pointer to this memory, empty for variables of this procedure
	contents:          Path, // how the caller gets what was in this memory from the beginning, empty when nothing
	is_mixed:          bool, // accessed as different types, so its fields can't be distinguished
	is_ref:            bool, // `&v` in `for &v in xs`, `reach` is then where the variable itself is stored
	unknown_allocator: bool, // contains a dynamic array or map which may pick `context.allocator` when it grows
	known_allocators:  [dynamic]string, // fields with dynamic arrays or maps which were given an allocator explicitly
	frees:             [dynamic]Free,
	guarded:           Set, // for memory allocated under a guard, what the guarded allocator reached before
	excluded:          Set, // the guard is ignored when the guarded allocator is one of these
}

// A pointer which only statements starting at offsets from `start` to `end` can find in memory.
Temporary :: struct {
	ref:   Ref,
	start: int,
	end:   int,
}

Free :: struct {
	field:    string, // the arena is this field of the variable, empty for the whole variable
	block:    int, // the arena is released at its end
	from:     int, // the block with the call, it's inside of `block` when `return` follows
	pos:      tokenizer.Pos, // of the `defer` or the call
	end:      int, // offset where the call ends
	handle:   string, // type of the argument which was freed
	deferred: bool,
	sure:     bool, // false when something else may happen instead
}

// `return`, `break` and others.
Exit :: struct {
	block:    int,
	pos:      tokenizer.Pos,
	replaces: int, // the named result which it sets, `ALL_RESULTS` or 0 for none
}

ALL_RESULTS :: -1

// A statement which sets a variable or a field of a structure passed by pointer: `x = ...`, `p.f = ...` or
// `return ...`.
Replacement :: struct {
	var:      int, // `ALL_RESULTS` for `return`
	field:    string, // empty for the whole variable
	block:    int,
	pos:      tokenizer.Pos, // of the `defer` or the statement
	end:      int, // offset where the statement ends
	deferred: bool, // only fields
}

Block :: struct {
	parent: int,
	start:  int, // offset
	end:    tokenizer.Pos,
	cond:   ^ast.Expr, // of `if`, nil for other blocks
	body:   int, // offset of the block executed when `cond` is true
	ctx:    int, // index of the variable for the current `context`
}

Phase :: enum {
	Flow, // repeated until everything known about variables stops growing
	Report,
}

Checker :: struct {
	p:            ^Program,
	procedure:    ^Procedure,
	exported:     ^tool_format.Exported_File,
	file:         ^ast.File,
	lit:          ^ast.Proc_Lit,
	phase:        Phase,
	changed:      bool,
	vars:         [dynamic]Var,
	blocks:       [dynamic]Block,
	var_ids:      map[int]int, // by offset of the declaration
	temp_ids:     map[rawptr]int, // by AST node
	block_ids:    map[rawptr]int, // by AST node
	source_ids:   map[Path]int, // by `Var.source`
	result_types: []string,
	results:      []Set, // everything returned
	escapes:      Set, // everything stored to `OUTSIDE`
	exits:        [dynamic]Exit,
	replacements: [dynamic]Replacement,
	last_result:  int, // index of the variable, 0 when results have no names
	knows_exits:  bool, // `exits`, `replacements` and `Var.frees` are complete
	has_replaced: bool, // some stored pointers are always replaced
	block:        int, // the current one
	offset:       int, // of the current statement
	deferred:     ^ast.Defer_Stmt, // the outermost one being walked
	defer_block:  int,
	defer_stmts:  []^ast.Stmt, // which are always executed by `deferred`
	tail:         []^ast.Stmt, // calls and `return` ending the current block or `deferred`, only they can release arenas
	freeing:      map[^ast.Call_Expr]bool, // calls which release an arena
	is_unchecked: bool, // already reported
	is_main:      bool, // there's no caller to report problems
}

// Fills `procedure.summary` and `procedure.diagnostics`, at most once per pass.
check_proc :: proc(p: ^Program, procedure: ^Procedure) {
	if procedure.pass == p.pass || procedure.is_current || procedure.is_too_complex {
		return
	}
	procedure.pass = p.pass
	procedure.is_current = true
	caller_pkg := p.pkg
	p.pkg = procedure.pkg
	defer p.pkg = caller_pkg
	procedure.diagnostics = make([dynamic]Diagnostic, p.allocator)
	lit := procedure.lit

	arena: virtual.Arena
	context.allocator = virtual.arena_allocator(&arena)
	defer virtual.arena_destroy(&arena)

	checker := Checker {
		p         = p,
		procedure = procedure,
		exported  = procedure.exported,
		file      = procedure.file,
		lit       = lit,
		block     = BODY_BLOCK,
		is_main   = lit == p.main,
	}
	c := &checker
	append(&c.blocks, Block{parent = -1}, Block{parent = OUTSIDE_BLOCK, end = lit.body.end})
	append(&c.vars, Var{name = "memory outside of the procedure", source = OUTSIDE_NAME})
	add(&c.vars[OUTSIDE].reach, {{var = OUTSIDE}})

	context_id := len(c.vars)
	append(&c.vars, Var{name = "`context`", type = CONTEXT_TYPE, block = BODY_BLOCK, death = BODY_BLOCK})
	c.vars[context_id].contents = make_path(c, "context")
	context_values: Set
	for field in CONTEXT_FIELDS {
		add(&context_values, put_in_field(load(c, one({var = context_id, target = field})), field)[:])
	}
	c.vars[context_id].reach, c.vars[context_id].contents = context_values, ""
	named_results: [dynamic]int
	if results := lit.type.results; results != nil {
		types: [dynamic]string
		for field in results.list {
			type := source_text(c.file, field.type)
			for name in field.names {
				append(&types, type)
				if entity := find_entity(c, name.pos.offset); entity != nil {
					c.var_ids[entity.offset] = len(c.vars)
					var := Var{name = fmt.aprintf("`%s`", entity.name), type = type}
					var.block, var.death = OUTSIDE_BLOCK, BODY_BLOCK
					append(&named_results, len(c.vars))
					append(&c.vars, var)
				} else {
					append(&named_results, OUTSIDE) // `_`
				}
			}
			if len(field.names) == 0 {
				append(&types, type)
			}
		}
		c.result_types = types[:]
		c.results = make([]Set, len(types))
		c.last_result = named_results[len(named_results) - 1] if len(named_results) > 0 else 0
	}

	c.blocks[BODY_BLOCK].ctx = context_id
	walk_body :: proc(c: ^Checker) {
		context_id := c.blocks[BODY_BLOCK].ctx
		defer c.blocks[BODY_BLOCK].ctx = context_id // the next walk starts with the original one
		if body, ok := c.lit.body.derived.(^ast.Block_Stmt); ok {
			walk_stmts(c, body.stmts)
		} else {
			walk_stmt(c, c.lit.body)
		}
	}
	for {
		c.changed = false
		walk_body(c)
		if c.changed {
			continue
		}
		if c.knows_exits || !c.has_replaced {
			break
		}
		// Start again without pointers which are always replaced.
		c.knows_exits = true
		for &var in c.vars[context_id + 1:] {
			var.reach = nil
		}
		for &result in c.results {
			result = nil
		}
		c.escapes = nil
	}
	c.phase = .Report
	walk_body(c)

	summary := &procedure.summary
	summarize_flows :: proc(c: ^Checker, dst: Path, values: Set, is_temporary := false) {
		for value in values {
			if src := source_of(c, value); src != "" {
				full_dst := make_path(c, string(dst), ".", value.field) if value.field != "" else dst
				if full_dst == src && strings.count(string(src), "^") == 1 {
					continue // the caller would add pointers which are there only during the call
				}
				extend_summary(c, &c.procedure.summary.flows, Flow{full_dst, src, is_temporary})
			}
		}
	}
	for var, id in c.vars {
		if var.source == "" {
			continue
		}
		summarize_flows(c, make_path(c, string(var.source), "^"), c.escapes if id == OUTSIDE else var.reach)
		for item in var.temporary {
			summarize_flows(c, make_path(c, string(var.source), "^"), one(item.ref), is_temporary = true)
		}
		for free in var.frees {
			sure := free.sure && free.from == BODY_BLOCK
			for exit in c.exits {
				sure &&= exit.pos.offset > free.pos.offset
			}
			extend_summary(c, &summary.frees, Freed_Path{source_of(c, {var = id, target = free.field}), sure})
		}
	}
	for type, i in c.result_types {
		if !has_pointers(c.p, type) {
			continue
		}
		if len(named_results) > 0 && named_results[i] != OUTSIDE {
			add(&c.results[i], c.vars[named_results[i]].reach[:])
		}
		summarize_flows(c, make_path(c, fmt.aprintf("return.%d", i)), c.results[i])
	}
}

make_path :: proc(c: ^Checker, parts: ..string) -> Path {
	path, _ := strings.intern_get(&c.p.paths, strings.concatenate(parts))
	return Path(path)
}

one :: proc(ref: Ref) -> (set: Set) {
	append(&set, ref)
	return
}

// Pointers stored in `field` of the current `context`.
load_context :: proc(c: ^Checker, field: string) -> Set {
	return load(c, one({var = c.blocks[c.block].ctx, target = field}))
}

// Changes `field` of `context`, or all of them when it's empty, for the rest of the current block. `node` identifies
// the change.
change_context :: proc(c: ^Checker, node: ^ast.Node, field: string, values: Set, keep_old := false) {
	id, found := c.temp_ids[node]
	if !found {
		id = len(c.vars)
		c.temp_ids[node] = id
		append(&c.vars, Var{name = "`context`", type = CONTEXT_TYPE, block = c.block, death = c.block})
	}
	all: Set
	for old in c.vars[c.blocks[c.block].ctx].reach {
		if field != "" && (old.field != field || keep_old) {
			add(&all, {old})
		}
	}
	for value in values {
		if field != "" {
			add(&all, {{field, value.var, value.target}})
		} else if value.field != "" {
			add(&all, {value})
		} else {
			for name in CONTEXT_FIELDS {
				add(&all, {{name, value.var, value.target}})
			}
		}
	}
	if add(&c.vars[id].reach, all[:]) {
		c.changed = true
	}
	c.blocks[c.block].ctx = id
}

// `values` are allocators. When one of them is the arena guarded by the closest guards, its new memory belongs to the
// guard. Callers have to check that the others are different arenas.
check_guards :: proc(c: ^Checker, values: Set) -> (result: Set) {
	temps := load_context(c, "temp_allocator")
	next_value: for value in values {
		if var := &c.vars[value.var]; !slice.contains(var.arenas[:], value.target) {
			append(&var.arenas, value.target)
		}
		for temp in temps {
			guard := c.vars[temp.var]
			for old in guard.guarded {
				if old.var != OUTSIDE && old.var == value.var && old.target == value.target {
					add(&result, {{value.field, temp.var, temp.target}})
					continue next_value
				}
			}
			other := source_of(c, value)
			if value.var == OUTSIDE || other == "" || contains_var(guard.excluded, value.var) {
				continue
			}
			for old in guard.guarded {
				if source := source_of(c, old); source != "" && old.var != OUTSIDE {
					extend_summary(c, &c.procedure.summary.aliases, Guarded_Alias{source, other})
				}
			}
		}
		add(&result, {value})
	}
	return
}

// How the caller gets the same pointer, empty for pointers to variables of this procedure.
source_of :: proc(c: ^Checker, ref: Ref) -> Path {
	source := c.vars[ref.var].source
	if ref.var == OUTSIDE && ref.target == UNKNOWN {
		return UNKNOWN_NAME
	}
	if source == "" || ref.target == "" {
		return source
	}
	return make_path(c, "&", string(source), "^.", ref.target)
}

extend_summary :: proc(c: ^Checker, items: ^[dynamic]$T, item: T) {
	for old in items {
		when T == Unverified_Path {
			if old.path == item.path {
				return
			}
		} else {
			if old == item {
				return
			}
			when T == Flow {
				if old == (Flow{item.dst, item.src, false}) {
					return
				}
			}
		}
	}
	if items.allocator.procedure == nil {
		items.allocator = c.p.allocator
	}
	append(items, item)
	when T == Flow {
		c.procedure.is_too_complex ||= c.procedure.is_dependency && len(items) > MAX_DEPENDENCY_FLOWS
	}
	recheck_users(c)
}

recheck_users :: proc(c: ^Checker) {
	for user in c.procedure.users {
		c.p.proc_list[user].is_current = false
		c.p.is_stale = true
	}
}

// Nobody sees diagnostics of dependencies, so their callers have to report them.
add_problem :: proc(c: ^Checker, pos: tokenizer.Pos, text: string) {
	if problem := &c.procedure.summary.problem; problem.text == "" {
		problem^ = {pos = pos, text = strings.clone(text, c.p.allocator)}
		recheck_users(c)
	}
}

report :: proc(c: ^Checker, kind: Diagnostic_Kind, pos: tokenizer.Pos, format: string, args: ..any) {
	if c.phase != .Report {
		return
	}
	text := fmt.aprintf(format, ..args)
	if c.procedure.is_dependency {
		add_problem(c, pos, text)
		return
	}
	for d in c.procedure.diagnostics {
		if d.pos.offset == pos.offset && d.text == text {
			return
		}
	}
	append(&c.procedure.diagnostics, Diagnostic{kind, pos, strings.clone(text, c.p.allocator)})
}

// Something isn't understood, but it matters only when `values` are local. Callers decide about their own memory.
unverified :: proc(c: ^Checker, values: Set, pos: tokenizer.Pos, format: string, args: ..any) {
	if c.phase != .Report {
		return
	}
	text := fmt.aprintf(format, ..args)
	all_values := add_temporary(c, values)
	if is_local(c, all_values) {
		report(c, .Unverified, pos, "%s", text)
	}
	pass_unverified(c, all_values, pos, text)
}

// `values` and temporary pointers which can be reached through them now.
add_temporary :: proc(c: ^Checker, values: Set) -> (result: Set) {
	add(&result, values[:])
	is_any := false
	for var in c.vars {
		for item in var.temporary {
			is_any ||= item.start <= c.offset && c.offset <= item.end
		}
	}
	if !is_any {
		return
	}
	reached, _ := follow(c, values, "*")
	for value in reached {
		for item in c.vars[value.var].temporary {
			if item.start <= c.offset && c.offset <= item.end {
				add(&result, {item.ref})
			}
		}
	}
	return
}

pass_unverified :: proc(c: ^Checker, values: Set, pos: tokenizer.Pos, text: string) {
	for value in values {
		if path := source_of(c, value); value.var != OUTSIDE && path != "" {
			extend_summary(c, &c.procedure.summary.unverified,
			               Unverified_Path{path, pos, strings.clone(text, c.p.allocator)})
		}
	}
}

add :: proc(set: ^Set, items: []Ref) -> (changed: bool) {
	next_item: for item in items {
		for old in set {
			// A pointer whose field isn't known covers those in all fields.
			if old.var == item.var && old.target == item.target && (old.field == item.field || old.field == "") {
				continue next_item
			}
		}
		append(set, item)
		changed = true
	}
	return
}

is_local :: proc(c: ^Checker, set: Set) -> bool {
	for item in set {
		if c.vars[item.var].source == "" || c.is_main && len(c.vars[item.var].frees) > 0 {
			return true
		}
	}
	return false
}

contains_var :: proc(set: Set, var: int) -> bool {
	for item in set {
		if item.var == var {
			return true
		}
	}
	return false
}

// The same pointers stored in `field`.
put_in_field :: proc(values: Set, field: string) -> (result: Set) {
	for value in values {
		add(&result, {{field, value.var, value.target}})
	}
	return
}

// Narrows places of structures to places of their `field`.
field_of :: proc(c: ^Checker, places: Set, field: string) -> (result: Set) {
	for place in places {
		target := place.target
		if target == "" && place.var != OUTSIDE && !c.vars[place.var].is_mixed {
			target = field
		}
		add(&result, {{"", place.var, target}})
	}
	return
}

// What can be read from `places`.
load :: proc(c: ^Checker, places: Set) -> (values: Set) {
	for place in places {
		var := c.vars[place.var]
		field := "" if var.is_mixed else place.target
		for i in 0 ..< len(var.reach) + len(var.temporary) {
			value: Ref
			if i < len(var.reach) {
				value = var.reach[i]
			} else {
				item := var.temporary[i - len(var.reach)]
				if c.offset < item.start || item.end < c.offset {
					continue
				}
				value = item.ref
			}
			if place.var == OUTSIDE {
				add(&values, {{"", OUTSIDE, place.target}})
			} else if field == "" && !var.is_mixed {
				add(&values, {value})
			} else if var.is_mixed || value.field == field || value.field == "" {
				add(&values, {{"", value.var, value.target}})
			}
		}
		if var.contents == "" {
			continue
		}
		// It points to memory of the caller.
		if strings.has_suffix(string(var.contents), "*") {
			add(&values, {{var = place.var}})
			continue
		}
		source := var.contents
		if strings.count(string(source), "^") == PARAM_DEPTH - 1 {
			source = make_path(c, string(source), "*")
		} else if field != "" {
			source = make_path(c, string(source), ".", field)
		}
		id, found := c.source_ids[source]
		if !found {
			id = len(c.vars)
			c.source_ids[source] = id
			is_deep := strings.has_suffix(string(source), "*")
			memory := Var {
				name     = fmt.aprintf("memory reached by `%s`", source),
				block    = OUTSIDE_BLOCK,
				death    = OUTSIDE_BLOCK,
				source   = source,
				contents = source if is_deep else make_path(c, string(source), "^"),
				is_mixed = is_deep,
			}
			type := var.type
			if field != "" {
				fields, _, _ := struct_fields(c.p, var.type)
				type = ""
				for candidate in fields {
					if candidate.name == field {
						type = candidate.type
					}
				}
			}
			if t := resolve_type(c.p, type); is_allocator(type) {
				// Newly allocated memory is empty and what the caller has allocated is reached by other parameters.
				memory.is_mixed, memory.contents = true, ""
			} else if strings.has_prefix(t, "^") {
				memory.type = t[1:]
			} else if element := element_type(c.p, t); element != "" && !has_pointers(c.p, element) {
				memory.contents = ""
			}
			append(&c.vars, memory)
		}
		add(&values, {{var = id}})
	}
	return
}

// Applies `operations` of a path to `start`, `places` are where the resulting values are stored.
follow :: proc(c: ^Checker, start: Set, operations: string) -> (values, places: Set) {
	add(&values, start[:])
	rest := operations
	for rest != "" {
		operation := rest[0]
		rest = rest[1:]
		switch operation {
		case '^':
			places = put_in_field(values, "")
			values = load(c, places)
		case '*':
			for add(&values, load(c, values)[:]) {
			}
		case '.':
			end := strings.index_any(rest, "^.*")
			field := rest[:end] if end >= 0 else rest
			rest = rest[len(field):]
			if len(places) > 0 {
				places = field_of(c, places, field)
				values = load(c, places)
				continue
			}
			selected: Set
			for value in values {
				if value.field == field || value.field == "" {
					add(&selected, {{"", value.var, value.target}})
				}
			}
			values = selected
		}
	}
	return
}

// Finds the field `name`, or the part which can be used as the structure `target`, in structures stored in `places`.
// Goes through fields with `using`.
find_field :: proc(c: ^Checker, places: Set, type, name, target: string) -> (result: Set, ok: bool) {
	result = places
	t := type
	next_type: for _ in 0 ..< 8 {
		if target != "" && same_fields(c.p, t, target) {
			return result, true
		}
		fields, is_raw_union, _ := struct_fields(c.p, t)
		for field in fields {
			if name != "" && field.name == name {
				return result if is_raw_union else field_of(c, result, name), true
			}
		}
		for field in using_fields(c.p, t) {
			if !provides(c.p, field.type, name, target) {
				continue
			}
			t = field.type
			if !is_raw_union {
				result = field_of(c, result, field.name)
			}
			if strings.has_prefix(t, "^") {
				t = t[1:]
				result = put_in_field(load(c, result), "")
			}
			continue next_type
		}
		break
	}
	return nil, false
}

// Memory behind `values` was used as `from` and is going to be used as `to`. Both are types of pointers.
convert_pointers :: proc(c: ^Checker, values: Set, from, to: string) {
	pointee :: proc(p: ^Program, type: string) -> string {
		t := resolve_type(p, type)
		for prefix in ([]string{"^", "[^]", "[]", "[dynamic]"}) {
			if strings.has_prefix(t, prefix) {
				return t[len(prefix):]
			}
		}
		return ""
	}
	target := pointee(c.p, to)
	if target == "" || !has_pointers(c.p, target) || same_fields(c.p, pointee(c.p, from), target) {
		return
	}
	switch t := resolve_type(c.p, target); {
	case t == "string", t == "cstring", t == "rawptr", strings.has_prefix(t, "^"), strings.has_prefix(t, "[^]"):
		return // fields aren't used to access it
	}
	for value in values {
		if value.var != OUTSIDE && !c.vars[value.var].is_mixed {
			c.vars[value.var].is_mixed = true
			c.changed = true
		}
	}
}

is_allocator :: proc(type: string) -> bool {
	return type == "Allocator" || strings.has_suffix(type, ".Allocator")
}

// Checks that `values` of `type` can be stored to `places` and records it. They are temporary when the called procedure
// replaces them.
store :: proc(c: ^Checker, places, values: Set, type: string, pos: tokenizer.Pos, is_temporary := false) {
	for place in places {
		var := &c.vars[place.var]
		values := values
		start, end, block, is_replaced := c.offset, c.offset, c.block, is_temporary && place.var != OUTSIDE
		// Memory of an arena is the same variable as the arena, so it's not known which object is replaced.
		if !is_replaced && place.target != "" && var.source != "" && !slice.contains(var.arenas[:], "") &&
		   !slice.contains(var.arenas[:], place.target) {
			start, end, block, is_replaced = find_replacement(c, place.var, place.target, c.offset)
			c.has_replaced ||= is_replaced
			is_replaced &&= c.knows_exits
		}
		if is_replaced {
			rest: Set
			for value in values {
				is_released := value.var == OUTSIDE // it's not known when
				if !is_temporary {
					target := c.vars[value.var]
					is_released ||= target.source == "" && !is_inside(c, block, target.death)
					for free in target.frees {
						is_released ||= !is_inside(c, block, free.block)
					}
				}
				if is_released {
					append(&rest, value)
					continue
				}
				field := "" if var.is_mixed else place.target if place.target != "" else value.field
				item := Temporary{{field, value.var, value.target}, start, end}
				if !slice.contains(var.temporary[:], item) {
					append(&var.temporary, item)
					c.changed = true
				}
			}
			values = rest
		}
		if c.phase == .Flow && place.var != OUTSIDE {
			// Most stores bring nothing new when the procedure is walked again.
			known := 0
			for value in values {
				field := "" if var.is_mixed else place.target if place.target != "" else value.field
				for old in var.reach {
					if old.var == value.var && old.target == value.target && (old.field == field || old.field == "") {
						known += 1
						break
					}
				}
			}
			if known == len(values) {
				continue
			}
		}
		if place.var == OUTSIDE && place.target == UNKNOWN {
			if c.phase == .Report && !can_store(c, place, values, pos) {
				report(c, .Unverified, pos, "it's not known how long the changed memory lives")
			}
			pass_unverified(c, values, pos, "it's not known how long the changed memory lives")
			continue
		}
		good := check_lifetimes(c, place, type if type != "" || place.target != "" else var.type, values, pos)
		if place.var == OUTSIDE {
			for value in good {
				if value.var != OUTSIDE {
					add(&c.escapes, {{"", value.var, value.target}})
				}
			}
			continue
		}
		// Reported values aren't added to memory of the caller, one mistake would be reported many times.
		stored := values if var.source == "" else good
		if var.is_mixed || place.target != "" {
			stored = put_in_field(stored, "" if var.is_mixed else place.target)
		}
		if add(&var.reach, stored[:]) {
			c.changed = true
		}
	}
}

// Reports `values` which may be released while memory of `holder` still exists and returns the others.
check_lifetimes :: proc(c: ^Checker, holder: Ref, type: string, values: Set, pos: tokenizer.Pos,
                        returned := false) -> (good: Set) {
	for value in values {
		from_caller := c.vars[value.var].source != ""
		if value.var == OUTSIDE ||
		   from_caller && c.vars[holder.var].source != "" && holder.var != OUTSIDE && !returned && !c.is_main {
			add(&good, {value}) // the caller knows more, it checks the same when it uses the summary
			continue
		}
		survives :: proc(c: ^Checker, holder: Ref, block: int, pos: tokenizer.Pos) -> bool {
			// Memory of `holder` survives the end of `block` when it was created before `block`.
			for b := c.blocks[block].parent; b != c.vars[holder.var].block; b = c.blocks[b].parent {
				if b < 0 {
					return false
				}
			}
			// Unless `holder` is an arena released there too and the block can't be left between the store and the
			// place which releases the arena.
			next_free: for free in c.vars[holder.var].frees {
				if free.field != "" && free.field != holder.target {
					continue
				}
				if !free.sure || free.block != block || free.from != block {
					continue
				}
				if free.deferred && free.pos.offset < pos.offset {
					return false
				}
				for exit in c.exits {
					// An exit inside of a loop can happen any time until the loop ends.
					last, b := exit.pos.offset, exit.block
					for b >= 0 && b != block {
						last, b = c.blocks[b].end.offset, c.blocks[b].parent
					}
					if b == block && pos.offset < last && exit.pos.offset < free.pos.offset {
						continue next_free
					}
				}
				return false
			}
			return true
		}

		ends, line := "", 0
		// Allocators stay usable after their arena is released.
		if !is_allocator(type) {
			for free in c.vars[value.var].frees {
				if !points_to_freed(c, value, value.var, free) || !survives(c, holder, free.block, pos) {
					continue
				}
				if type != "" && type == free.handle {
					report(c, .Unverified, pos, "cannot tell whether this is the arena freed on line %d or its memory",
					       free.pos.line)
				} else {
					ends, line = "is freed", free.pos.line
					break
				}
			}
		}
		if ends == "" && !from_caller && survives(c, holder, c.vars[value.var].death, pos) {
			ends, line = "goes out of scope", c.blocks[c.vars[value.var].death].end.line
		}
		is_named_result := !returned && holder.var != OUTSIDE && c.vars[holder.var].source == "" &&
		                   c.vars[holder.var].block == OUTSIDE_BLOCK
		if ends != "" && is_named_result {
			if _, _, _, is_replaced := find_replacement(c, holder.var, "", pos.offset); is_replaced {
				ends = ""
			}
		}
		if ends == "" {
			add(&good, {value})
			continue
		}
		subject := "the returned value" if returned else c.vars[holder.var].name
		problem := fmt.aprintf("may point to %s, which %s on line %d", c.vars[value.var].name, ends, line)
		was_reported := false
		for d in c.procedure.diagnostics {
			// One call can store the same pointer to many places.
			was_reported ||= d.kind == .Error && d.pos.offset == pos.offset && strings.has_suffix(d.text, problem)
		}
		if !was_reported {
			report(c, .Error, pos, "%s %s", subject, problem)
		}
	}
	return
}

is_inside :: proc(c: ^Checker, inner, outer: int) -> bool {
	for b := inner; b >= 0; b = c.blocks[b].parent {
		if b == outer {
			return true
		}
	}
	return false
}

// Finds what always replaces the value stored at `offset` in the current block to the named result `var`, or to `field`
// of `var` when it isn't empty. Only statements from `start` to `end` can see the value, `block` is the one with
// the replacement.
find_replacement :: proc(c: ^Checker, var: int, field: string, offset: int) -> (start, end, block: int, ok: bool) {
	// Whether `e` is true only when the variable contains no pointers.
	implies_empty :: proc(c: ^Checker, e: ^ast.Expr, var: int) -> bool {
		binary := ast.unparen_expr(e).derived_expr.(^ast.Binary_Expr) or_return
		if binary.op.kind == .Cmp_Or {
			return implies_empty(c, binary.left, var) && implies_empty(c, binary.right, var)
		}
		ident := binary.left.derived_expr.(^ast.Ident) or_return
		entity := find_entity(c, ident.pos.offset)
		if binary.op.kind != .Cmp_Eq || entity == nil || entity.offset not_in c.var_ids ||
		   c.var_ids[entity.offset] != var {
			return false
		}
		if selector, ok := binary.right.derived_expr.(^ast.Selector_Expr); ok {
			// Strings are the only constants with pointers. The variable may have the same text at a different place.
			constant := find_entity(c, selector.field.pos.offset)
			return constant != nil && constant.kind == .Constant && !strings.has_prefix(constant.value, "\"")
		}
		value := source_text(c.file, binary.right)
		return value == "nil" || value == `""`
	}

	if c.deferred != nil {
		return
	}
	replacement: ^Replacement // the first one which can't be skipped by leaving a nested block
	for &candidate in c.replacements {
		if !(candidate.var == var && candidate.field == field || field == "" && candidate.var == ALL_RESULTS) ||
		   !is_inside(c, c.block, candidate.block) {
			continue
		}
		if candidate.deferred {
			if candidate.pos.offset < offset {
				// It can't be skipped. What is deferred sooner runs later.
				return candidate.pos.offset, c.blocks[candidate.block].end.offset, candidate.block, true
			}
		} else if candidate.pos.offset > offset && (replacement == nil || candidate.end < replacement.end) {
			replacement = &candidate
		}
	}
	if replacement == nil {
		return
	}
	// Blocks which end before the replacement may be loops, so everything in them can follow.
	start = offset
	for b := c.block; b != replacement.block; b = c.blocks[b].parent {
		start = c.blocks[b].start
	}
	next_exit: for exit in c.exits {
		if exit.pos.offset < start || replacement.end <= exit.pos.offset ||
		   field == "" && (exit.replaces == var || exit.replaces == ALL_RESULTS) {
			continue
		}
		inner := exit.block
		for b := c.blocks[inner].parent; b >= 0; b = c.blocks[b].parent {
			// The condition must be evaluated after the value is stored.
			block := c.blocks[b]
			if block.cond != nil && c.blocks[inner].start == block.body &&
			   (block.cond.pos.offset > offset || !is_inside(c, c.block, b)) && implies_empty(c, block.cond, var) {
				continue next_exit
			}
			inner = b
		}
		return 0, 0, 0, false
	}
	return start, replacement.end, replacement.block, true
}

// Like `check_lifetimes`, but reports nothing.
can_store :: proc(c: ^Checker, holder: Ref, values: Set, pos: tokenizer.Pos) -> bool {
	phase := c.phase
	c.phase = .Flow
	good := check_lifetimes(c, holder, "", values, pos)
	c.phase = phase
	return len(good) == len(values)
}

// `elements` are going to be stored in dynamic arrays or maps in `places`. They use `allocator` when they don't
// have an allocator yet.
grow :: proc(c: ^Checker, places, allocator, elements: Set, name: string, pos: tokenizer.Pos) {
	memory := check_guards(c, allocator)
	for place in places {
		var := c.vars[place.var]
		// Memory of an arena can contain more arrays, each may use a different allocator.
		is_single := place.target == "" && is_growing(c.p, var.type)
		fields, _, _ := struct_fields(c.p, var.type)
		for field in fields {
			is_single ||= field.name == place.target
		}
		is_empty := var.source == ""
		for value in load(c, one(place)) {
			is_empty &&= contains_var(memory, value.var)
		}
		is_known := is_single && slice.contains(var.known_allocators[:], place.target)
		if is_known || is_single && !is_empty && !var.unknown_allocator && var.source == "" {
			continue
		}
		if is_empty {
			store(c, one(place), memory, "", pos)
			continue
		}
		is_ok := can_store(c, place, memory, pos)
		for ref in memory {
			is_ok &&= can_store(c, ref, elements, pos)
		}
		if !is_ok {
			report(c, .Unverified, pos, "the allocator used by `%s` is not known", name)
			continue
		}
		if var.source == "" {
			store(c, one(place), memory, "", pos)
			continue
		}
		if place.var == OUTSIDE && place.target == UNKNOWN {
			pass_unverified(c, memory, pos, "it's not known how long the changed memory lives")
			continue
		}
		for ref in memory {
			if source := source_of(c, ref); source != "" && ref.var != OUTSIDE {
				path := make_path(c, string(var.source), "^")
				if place.target != "" {
					path = make_path(c, string(path), ".", place.target)
				}
				extend_summary(c, &c.procedure.summary.growths, Growth{path, source})
			}
		}
	}
}

// Whether `ref` may point to memory of the arena released by `free` of the variable `var`.
points_to_freed :: proc(c: ^Checker, ref: Ref, var: int, free: Free) -> bool {
	return ref.var == var && (free.field == "" || free.field == ref.target || c.vars[var].is_mixed)
}

source_text :: proc(file: ^ast.File, node: ^ast.Node) -> string {
	if node == nil {
		return ""
	}
	return file.src[node.pos.offset:min(node.end.offset, len(file.src))]
}

find_entity :: proc(c: ^Checker, offset: int) -> ^tool_format.Entity {
	idents := tool_format.find_idents(c.exported.uses, offset)
	if len(idents) == 0 {
		idents = tool_format.find_idents(c.exported.definitions, offset)
	}
	if len(idents) == 0 {
		return nil
	}
	return &c.p.semantics.entities[idents[0].entity]
}

entity_type :: proc(c: ^Checker, entity: ^tool_format.Entity) -> string {
	if entity == nil || entity.type < 0 {
		return ""
	}
	return c.p.semantics.types[entity.type]
}

// The variable of the declaration at `offset`, created in the current block when it's new.
declare :: proc(c: ^Checker, entity: ^tool_format.Entity) -> int {
	if entity.file != c.exported.file || entity.offset < c.lit.pos.offset || entity.offset >= c.lit.end.offset {
		return OUTSIDE
	}
	for attribute in entity.attributes {
		if attribute.name == "static" || attribute.name == "thread_local" {
			return OUTSIDE
		}
	}
	if id, found := c.var_ids[entity.offset]; found {
		return id
	}
	type := entity_type(c, entity)
	var := Var{name = fmt.aprintf("`%s`", entity.name), type = type, block = c.block, death = c.block}
	if entity.kind == .Parameter {
		var.block, var.death = BODY_BLOCK, BODY_BLOCK
		if has_pointers(c.p, type) {
			var.contents = make_path(c, entity.name)
		}
	}
	c.var_ids[entity.offset] = len(c.vars)
	append(&c.vars, var)
	return len(c.vars) - 1
}

// A temporary holding `values`. Like the compiler, it keeps the memory until the end of the procedure, even though
// the values are from the current block.
temporary :: proc(c: ^Checker, node: ^ast.Node, values: Set) -> (place: Set) {
	id, found := c.temp_ids[node]
	if !found {
		id = len(c.vars)
		c.temp_ids[node] = id
		append(&c.vars, Var{name = "a temporary on the stack", block = c.block, death = BODY_BLOCK})
	}
	if add(&c.vars[id].reach, values[:]) {
		c.changed = true
	}
	add(&place, {{var = id}})
	return
}

enter_block :: proc(c: ^Checker, node: ^ast.Node) -> (previous: int) {
	previous = c.block
	id, found := c.block_ids[node]
	if !found {
		id = len(c.blocks)
		c.block_ids[node] = id
		append(&c.blocks, Block{parent = c.block, start = node.pos.offset, end = node.end})
	}
	c.blocks[id].ctx = c.blocks[c.block].ctx
	c.block = id
	return
}

is_type_expr :: proc(c: ^Checker, e: ^ast.Expr) -> bool {
	#partial switch n in ast.unparen_expr(e).derived_expr {
	case ^ast.Ident:
		entity := find_entity(c, n.pos.offset)
		return entity != nil && entity.kind == .Type
	case ^ast.Selector_Expr:
		return is_type_expr(c, n.field)
	case ^ast.Call_Expr:
		// `Maybe(int)` is a type, but `string(x)` is a conversion.
		return is_type_expr(c, n.expr) && (len(n.args) != 1 || is_type_expr(c, n.args[0]))
	case ^ast.Typeid_Type, ^ast.Helper_Type, ^ast.Distinct_Type, ^ast.Poly_Type, ^ast.Proc_Type, ^ast.Pointer_Type,
	     ^ast.Multi_Pointer_Type, ^ast.Array_Type, ^ast.Dynamic_Array_Type, ^ast.Fixed_Capacity_Dynamic_Array_Type,
	     ^ast.Struct_Type, ^ast.Union_Type, ^ast.Enum_Type, ^ast.Bit_Set_Type, ^ast.Map_Type, ^ast.Relative_Type,
	     ^ast.Matrix_Type, ^ast.Bit_Field_Type:
		return true
	}
	return false
}

type_of :: proc(c: ^Checker, e: ^ast.Expr) -> string {
	if e == nil {
		return ""
	}
	#partial switch n in e.derived_expr {
	case ^ast.Ident:
		if entity := find_entity(c, n.pos.offset); entity != nil && entity.kind != .Type {
			type := entity_type(c, entity)
			if id, found := c.var_ids[entity.offset]; found && type == "" {
				return c.vars[id].type // set by a type switch
			}
			return type
		}
	case ^ast.Implicit:
		return CONTEXT_TYPE
	case ^ast.Selector_Expr:
		return type_of(c, n.field)
	case ^ast.Paren_Expr:
		return type_of(c, n.expr)
	case ^ast.Deref_Expr:
		return strings.trim_prefix(resolve_type(c.p, type_of(c, n.expr)), "^")
	case ^ast.Index_Expr:
		return element_type(c.p, type_of(c, n.expr))
	case ^ast.Slice_Expr:
		t := resolve_type(c.p, type_of(c, n.expr))
		if strings.has_prefix(t, "^") {
			t = resolve_type(c.p, t[1:])
		}
		if strings.has_prefix(t, "[") {
			return strings.concatenate({"[]", after_brackets(t)})
		}
		return t
	case ^ast.Unary_Expr:
		t := type_of(c, n.expr)
		if n.op.kind != .And {
			return t
		}
		return strings.concatenate({"^", t}) if t != "" else ""
	case ^ast.Comp_Lit:
		return source_text(c.file, n.type)
	case ^ast.Type_Cast:
		return source_text(c.file, n.type)
	case ^ast.Type_Assertion:
		if is_type_expr(c, n.type) {
			return source_text(c.file, n.type)
		}
	case ^ast.Or_Return_Expr:
		return type_of(c, n.expr)
	case ^ast.Or_Branch_Expr:
		return type_of(c, n.expr)
	case ^ast.Or_Else_Expr:
		return type_of(c, n.x)
	case ^ast.Ternary_If_Expr:
		type := type_of(c, n.x)
		return type_of(c, n.y) if strings.has_prefix(type, "untyped ") else type
	case ^ast.Call_Expr:
		if is_type_expr(c, n.expr) {
			return source_text(c.file, ast.unparen_expr(n.expr))
		}
		if results, ok := result_types(c.p, type_of(c, n.expr)); ok && len(results) > 0 {
			return results[0]
		}
	}
	return ""
}

// Where the value of `e` is stored.
place_of :: proc(c: ^Checker, e: ^ast.Expr) -> (place: Set) {
	#partial switch n in e.derived_expr {
	case ^ast.Paren_Expr:
		return place_of(c, n.expr)

	case ^ast.Implicit:
		return one({var = c.blocks[c.block].ctx})

	case ^ast.Deref_Expr:
		return put_in_field(eval(c, n.expr), "")

	case ^ast.Ident:
		entity := find_entity(c, n.pos.offset)
		if entity == nil {
			if !c.is_unchecked {
				report(c, .Unverified, n.pos, "`%s` was not type checked, is the procedure never used?", n.name)
			}
			c.is_unchecked ||= c.phase == .Report
			return
		}
		#partial switch entity.kind {
		case .Variable, .Parameter:
			id := declare(c, entity)
			if c.vars[id].is_ref {
				place = put_in_field(c.vars[id].reach, "")
			} else {
				add(&place, {{var = id}})
			}
		case .Field:
			report(c, .Unverified, n.pos, "`%s` is a field accessed by `using`, which is not supported", n.name)
		}
		return

	case ^ast.Selector_Expr:
		entity := find_entity(c, n.field.pos.offset)
		if entity != nil && entity.kind != .Field {
			return place_of(c, n.field) // package member or enum value
		}
		type_name := type_of(c, n.expr)
		t := resolve_type(c.p, type_name)
		if strings.has_prefix(t, "^") {
			place = put_in_field(eval(c, n.expr), "")
			type_name = t[1:]
			t = resolve_type(c.p, type_name)
		} else {
			place = place_of(c, n.expr)
		}
		if t == "any" || entity == nil && t != "" { // swizzling
			return
		}
		if exact, ok := find_field(c, place, type_name, n.field.name, ""); ok {
			return exact
		}
		is_direct := false
		if entity != nil && entity.file >= 0 {
			// The type's definition isn't known when its name isn't used or is ambiguous.
			// But it's known where the field is declared.
			if file := load_file(c.p, c.p.semantics.files[entity.file]); file != nil {
				short_name := type_name[strings.last_index_byte(type_name, '.') + 1:]
				for decl in file.decls {
					value_decl := decl.derived_stmt.(^ast.Value_Decl) or_continue
					if entity.offset < value_decl.pos.offset || value_decl.end.offset <= entity.offset ||
					   source_text(file, value_decl.names[0]) != short_name || len(value_decl.values) != 1 {
						continue
					}
					is_direct = true
					struct_type := value_decl.values[0].derived_expr.(^ast.Struct_Type) or_continue
					// The value may also be another structure of the same name which contains this one by `using`.
					is_exact := !struct_type.is_raw_union
					for &other in c.p.semantics.entities {
						if is_exact && other.kind == .Type && other.name == short_name {
							is_exact = len(declared_using_fields(c.p, &other)) == 0
						}
					}
					if is_exact {
						return field_of(c, place, n.field.name)
					}
				}
			}
		}
		if !is_direct {
			// The field may be reached through another pointer.
			unverified(c, place, n.field.pos, "cannot tell where the field `%s` is stored", n.field.name)
		}
		return

	case ^ast.Index_Expr, ^ast.Matrix_Index_Expr:
		base: ^ast.Expr
		if index, ok := n.(^ast.Index_Expr); ok {
			base = index.expr
			eval(c, index.index)
		} else {
			base = n.(^ast.Matrix_Index_Expr).expr
		}
		t := resolve_type(c.p, type_of(c, base))
		if strings.has_prefix(t, "^") {
			place = put_in_field(eval(c, base), "")
			if t = resolve_type(c.p, t[1:]); !is_inline_array(t) && !strings.has_prefix(t, "matrix[") {
				place = put_in_field(load(c, place), "")
			}
			return
		}
		if is_inline_array(t) || strings.has_prefix(t, "matrix[") {
			return place_of(c, base)
		}
		place = put_in_field(eval(c, base), "")
		if element_type(c.p, t) == "" {
			unverified(c, place, base.pos, "the type of the indexed expression is not known")
		}
		return
	}
	return temporary(c, e, eval(c, e))
}

// What the value of `e` points to. `expected` is the type of the destination when it's known.
eval :: proc(c: ^Checker, e: ^ast.Expr, expected := "") -> (values: Set) {
	if e == nil {
		return
	}
	type := type_of(c, e)
	if resolve_type(c.p, expected) == "any" && resolve_type(c.p, type) != "any" &&
	   type != "" && !strings.has_prefix(type, "untyped ") {
		return place_of(c, e) // the conversion takes a pointer
	}
	if expected != "" && type != "" && !same_fields(c.p, type, expected) {
		// `using` allows structures and pointers to them to be converted to a type with different fields.
		_, _, from_struct := struct_fields(c.p, type)
		_, _, to_struct := struct_fields(c.p, expected)
		if from_struct && to_struct {
			return put_in_field(eval(c, e), "")
		}
		if strings.has_prefix(resolve_type(c.p, type), "^") && strings.has_prefix(resolve_type(c.p, expected), "^") {
			values = eval(c, e)
			from, to := resolve_type(c.p, type)[1:], resolve_type(c.p, expected)[1:]
			if exact, ok := find_field(c, put_in_field(values, ""), from, "", to); ok {
				return exact
			}
			// It's not known which field was used, it may also be a pointer.
			convert_pointers(c, values, type, expected)
			add(&values, put_in_field(load(c, values), "")[:])
			return
		}
	}
	values = eval_unconverted(c, e, type, expected)
	if is_allocator(type) {
		return check_guards(c, values)
	}
	if type != "" && !has_pointers(c.p, type) {
		return nil
	}
	return
}

// Used only by `eval`. `type` is the type of `e`, the result may contain pointers which don't fit into it.
eval_unconverted :: proc(c: ^Checker, e: ^ast.Expr, type, expected: string) -> (values: Set) {
	// Checks that a value read from `place` doesn't point to an arena which is already released.
	check_freed :: proc(c: ^Checker, e: ^ast.Expr, type: string, place, values: Set) {
		if c.phase != .Report || is_allocator(type) || type != "" && !has_pointers(c.p, type) {
			return
		}
		for var, id in c.vars {
			for free in var.frees {
				is_after := false
				if c.deferred != nil && c.deferred.pos.offset < free.pos.offset {
					for b := free.from; b >= free.block; b = c.blocks[b].parent {
						is_after ||= b == c.defer_block
					}
				} else if e.pos.offset > free.end {
					is_after = c.deferred == nil && !free.deferred && c.block == free.from ||
					           c.deferred != nil && c.deferred.pos.offset == free.pos.offset
				}
				is_freed, was_reported := false, false
				for value in values {
					is_freed ||= points_to_freed(c, value, id, free)
				}
				for ref in place {
					was_reported ||= points_to_freed(c, ref, id, free)
				}
				if !is_after || was_reported {
					continue
				}
				if is_freed && type != "" && type == free.handle {
					report(c, .Unverified, e.pos,
					       "cannot tell whether `%s` is the arena freed on line %d or its memory",
					       source_text(c.file, e), free.pos.line)
				} else if is_freed {
					report(c, .Error, e.pos, "`%s` may point to %s, which is already freed on line %d",
					       source_text(c.file, e), var.name, free.pos.line)
				} else if var.source != "" {
					unverified(c, values, e.pos, "`%s` is used after %s is freed on line %d",
					           source_text(c.file, e), var.name, free.pos.line)
				}
			}
		}
	}

	check_cast :: proc(c: ^Checker, type: string, values: Set, pos: tokenizer.Pos) {
		if !has_pointers(c.p, type) {
			unverified(c, values, pos, "a pointer is hidden by the conversion to `%s`", type)
		}
	}

	switch n in e.derived_expr {
	case ^ast.Ident:
		entity := find_entity(c, n.pos.offset)
		if entity == nil || entity.kind == .Variable || entity.kind == .Parameter || entity.kind == .Field {
			place := place_of(c, e)
			values = load(c, place)
			check_freed(c, e, type, place, values)
		}

	case ^ast.Selector_Expr:
		entity := find_entity(c, n.field.pos.offset)
		if entity == nil || entity.kind == .Variable || entity.kind == .Field {
			place := place_of(c, e)
			values = load(c, place)
			check_freed(c, e, type, place, values)
		}

	case ^ast.Implicit, ^ast.Index_Expr, ^ast.Matrix_Index_Expr, ^ast.Deref_Expr:
		place := place_of(c, e)
		values = load(c, place)
		check_freed(c, e, type, place, values)

	case ^ast.Paren_Expr:
		values = eval(c, n.expr, expected)

	case ^ast.Unary_Expr:
		if n.op.kind != .And {
			values = eval(c, n.expr)
			return
		}
		values = place_of(c, n.expr)
		// Allocators may point to arenas released before the allocator itself, see `check_lifetimes`.
		if is_allocator(type_of(c, n.expr)) {
			add(&values, put_in_field(load(c, values), "")[:])
		}

	case ^ast.Slice_Expr:
		eval(c, n.low)
		eval(c, n.high)
		t := resolve_type(c.p, type_of(c, n.expr))
		if is_inline_array(t) {
			values = place_of(c, n.expr)
		} else {
			values = eval(c, n.expr)
			if strings.has_prefix(t, "^") && !is_inline_array(resolve_type(c.p, t[1:])) {
				values = load(c, values)
			} else if t == "" {
				unverified(c, values, n.expr.pos, "the type of the sliced expression is not known")
			}
		}

	case ^ast.Comp_Lit:
		t := type if type != "" else expected
		resolved := resolve_type(c.p, t)
		elem := element_type(c.p, t)
		fields, is_raw_union, _ := struct_fields(c.p, t)
		for item, i in n.elems {
			item_type, value := elem, item
			field: Struct_Field
			if i < len(fields) {
				field = fields[i]
			}
			if pair, ok := item.derived_expr.(^ast.Field_Value); ok {
				value = pair.value
				if strings.has_prefix(resolved, "map[") {
					add(&values, eval(c, pair.field)[:])
				} else if elem == "" {
					field = {type = type_of(c, pair.field)}
					for candidate in fields {
						if candidate.name == source_text(c.file, pair.field) {
							field.name = candidate.name
						}
					}
				}
			}
			if elem != "" {
				add(&values, eval(c, value, item_type)[:])
			} else {
				add(&values, put_in_field(eval(c, value, field.type), field.name if !is_raw_union else "")[:])
			}
		}
		if len(n.elems) == 0 {
			return
		}
		if strings.has_prefix(resolved, "[]") {
			values = temporary(c, n, values)
		} else if is_growing(c.p, t) {
			memory := check_guards(c, load_context(c, "allocator"))
			store(c, memory, values, "", n.pos)
			values = memory
		} else if t == "" {
			report(c, .Unverified, n.pos, "the type of the literal is not known")
		}

	case ^ast.Binary_Expr:
		left, right := eval(c, n.left), eval(c, n.right)
		#partial switch n.op.kind {
		case .Cmp_Eq, .Not_Eq, .Lt, .Gt, .Lt_Eq, .Gt_Eq, .Cmp_And, .Cmp_Or, .In, .Not_In, .Range_Half, .Range_Full:
		case:
			add(&values, left[:])
			add(&values, right[:])
		}

	case ^ast.Ternary_If_Expr:
		eval(c, n.cond)
		add(&values, eval(c, n.x, expected)[:])
		add(&values, eval(c, n.y, expected)[:])

	case ^ast.Ternary_When_Expr:
		add(&values, eval(c, n.x, expected)[:])
		add(&values, eval(c, n.y, expected)[:])

	case ^ast.Type_Assertion:
		values = eval(c, n.expr)
		if resolve_type(c.p, type_of(c, n.expr)) == "any" {
			values = load(c, values)
		}

	case ^ast.Type_Cast:
		values = eval(c, n.expr, type if n.tok.kind != .Transmute else "")
		if n.tok.kind == .Transmute {
			values = put_in_field(values, "")
		}
		convert_pointers(c, values, type_of(c, n.expr), type)
		check_cast(c, type, values, n.pos)

	case ^ast.Auto_Cast:
		values = eval(c, n.expr, expected)
		if expected != "" {
			check_cast(c, expected, values, n.pos)
		}

	case ^ast.Or_Else_Expr, ^ast.Or_Return_Expr, ^ast.Or_Branch_Expr, ^ast.Call_Expr:
		if call, ok := n.(^ast.Call_Expr); ok && is_type_expr(c, call.expr) {
			for arg in call.args {
				value := eval(c, arg, type)
				convert_pointers(c, value, type_of(c, arg), type)
				add(&values, value[:])
			}
			check_cast(c, type, values, call.pos)
			return
		}
		if results := eval_multi(c, e); len(results) > 0 {
			values = results[0]
		}

	case ^ast.Selector_Call_Expr:
		add(&values, eval(c, n.expr)[:])
		for arg in n.call.args {
			add(&values, eval(c, arg)[:])
		}
		add(&values, c.vars[c.blocks[c.block].ctx].reach[:])
		unverified(c, values, n.pos, "calls with `->` are not supported")
		values = nil
		add(&values, {{var = OUTSIDE}})

	case ^ast.Ellipsis:
		values = eval(c, n.expr)
	case ^ast.Tag_Expr:
		values = eval(c, n.expr, expected)
	case ^ast.Field_Value:
		values = eval(c, n.value)

	case ^ast.Undef, ^ast.Basic_Lit, ^ast.Basic_Directive, ^ast.Implicit_Selector_Expr, ^ast.Proc_Group,
	     ^ast.Proc_Lit: // checked on its own, it can't capture variables
	case ^ast.Typeid_Type, ^ast.Helper_Type, ^ast.Distinct_Type, ^ast.Poly_Type, ^ast.Proc_Type, ^ast.Pointer_Type,
	     ^ast.Multi_Pointer_Type, ^ast.Array_Type, ^ast.Dynamic_Array_Type, ^ast.Fixed_Capacity_Dynamic_Array_Type,
	     ^ast.Struct_Type, ^ast.Union_Type, ^ast.Enum_Type, ^ast.Bit_Set_Type, ^ast.Map_Type, ^ast.Relative_Type,
	     ^ast.Matrix_Type, ^ast.Bit_Field_Type:

	case ^ast.Bad_Expr, ^ast.Asm_Template, ^ast.Asm_Register, ^ast.Asm_Label, ^ast.Asm_Memory_Operand,
	     ^ast.Asm_Register_Group:
		report(c, .Unverified, e.pos, "this expression is not supported")
	}
	return
}

// Like `eval` for expressions with any number of results.
eval_multi :: proc(c: ^Checker, e: ^ast.Expr, expected := "") -> []Set {
	#partial switch n in e.derived_expr {
	case ^ast.Paren_Expr:
		return eval_multi(c, n.expr, expected)

	case ^ast.Or_Else_Expr:
		results := make([]Set, 1)
		if left := eval_multi(c, n.x, expected); len(left) > 0 {
			add(&results[0], left[0][:])
		}
		add(&results[0], eval(c, n.y, expected)[:])
		return results

	case ^ast.Or_Return_Expr, ^ast.Or_Branch_Expr:
		returning, returns := n.(^ast.Or_Return_Expr)
		results := eval_multi(c, returning.expr if returns else n.(^ast.Or_Branch_Expr).expr)
		if len(results) == 0 {
			return nil
		}
		last := len(results) - 1
		add_exit(c, e.pos, c.last_result if returns else 0)
		if returns && len(c.result_types) > 0 {
			type := c.result_types[len(c.result_types) - 1]
			if has_pointers(c.p, type) {
				good := check_lifetimes(c, {var = OUTSIDE}, type, results[last], e.pos, returned = true)
				add(&c.results[len(c.results) - 1], good[:])
			}
		}
		// `x.(T) or_return` and `m[k] or_return` have only one set.
		inner := ast.strip_or_return_expr(e)
		if _, is_call := inner.derived_expr.(^ast.Call_Expr); !is_call {
			return results
		}
		return results[:last]

	case ^ast.Call_Expr:
		if !is_type_expr(c, n.expr) {
			results := eval_call(c, n)
			types, _ := result_types(c.p, type_of(c, n.expr))
			for type, i in types[:min(len(types), len(results))] {
				if is_allocator(type) {
					results[i] = check_guards(c, results[i])
				} else if !has_pointers(c.p, type) {
					results[i] = nil
				}
			}
			return results
		}
	}
	results := make([]Set, 1)
	results[0] = eval(c, e, expected)
	return results
}

add_exit :: proc(c: ^Checker, pos: tokenizer.Pos, replaces := 0) {
	for exit in c.exits {
		if exit.pos.offset == pos.offset {
			return
		}
	}
	append(&c.exits, Exit{c.block, pos, replaces})
	c.changed = true
}

add_replacement :: proc(c: ^Checker, var: int, field: string, stmt: ^ast.Stmt) {
	pos, block := stmt.pos, c.block
	if c.deferred != nil {
		pos, block = c.deferred.pos, c.defer_block
	}
	for replacement in c.replacements {
		if replacement.pos.offset == pos.offset && replacement.var == var && replacement.field == field {
			return
		}
	}
	append(&c.replacements, Replacement{var, field, block, pos, stmt.end.offset, c.deferred != nil})
	c.changed = true
}

eval_call :: proc(c: ^Checker, call: ^ast.Call_Expr) -> (results: []Set) {
	callee := ast.unparen_expr(call.expr)
	entity: ^tool_format.Entity
	#partial switch n in callee.derived_expr {
	case ^ast.Basic_Directive:
		return nil // `#load` and others are evaluated at compile time
	case ^ast.Ident:
		entity = find_entity(c, n.pos.offset)
	case ^ast.Selector_Expr:
		entity = find_entity(c, n.field.pos.offset)
	}
	callee_text := source_text(c.file, callee)
	if entity != nil && entity.kind == .Procedure {
		ident := callee
		if selector, ok := callee.derived_expr.(^ast.Selector_Expr); ok {
			ident = selector.field
		}
		if len(tool_format.find_idents(c.exported.uses, ident.pos.offset)) > 1 {
			entity = nil // instantiations of this procedure call different ones
		}
	}

	callee_type := ""
	if entity != nil && entity.type >= 0 {
		callee_type = c.p.semantics.types[entity.type] // even when it's generic
	} else if entity == nil {
		callee_type = type_of(c, callee)
	}
	if types, ok := result_types(c.p, callee_type); ok {
		results = make([]Set, len(types))
	} else {
		results = make([]Set, 8) // more than anyone unpacks
	}

	if entity != nil && entity.kind == .Builtin {
		values: Set
		for arg in call.args {
			add(&values, eval(c, arg)[:])
		}
		switch entity.name {
		case "raw_data", "expand_values", "min", "max", "clamp", "soa_zip", "soa_unzip":
			for &result in results {
				add(&result, values[:])
			}
		case:
			if entity.pkg == "intrinsics" {
				unverified(c, values, call.pos, "intrinsic `%s` is not supported", entity.name)
			}
		}
		return
	}

	// Find the declaration. Annotations use names of parameters and results, and omitted arguments need default values.
	lit: ^ast.Proc_Lit
	callee_file: ^ast.File
	if entity != nil && entity.kind == .Procedure && entity.file >= 0 {
		callee_file = load_file(c.p, c.p.semantics.files[entity.file])
	}
	declaration := Declaration{entity.file, entity.offset} if callee_file != nil else {}
	if found, ok := c.p.proc_lits[declaration]; ok && callee_file != nil {
		lit = found
	} else if callee_file != nil {
		Finder :: struct {
			offset: int,
			lit:    ^ast.Proc_Lit,
		}
		finder := Finder{offset = entity.offset}
		visitor := ast.Visitor {
			visit = proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
				finder := (^Finder)(v.data)
				if node == nil || finder.lit != nil ||
				   finder.offset < node.pos.offset || node.end.offset < finder.offset {
					return nil
				}
				if decl, ok := node.derived.(^ast.Value_Decl); ok {
					for name, i in decl.names {
						if name.pos.offset == finder.offset && i < len(decl.values) {
							finder.lit, _ = decl.values[i].derived.(^ast.Proc_Lit)
							return nil
						}
					}
				}
				return v
			},
			data = &finder,
		}
		for decl in callee_file.decls {
			ast.walk(&visitor, decl)
		}
		lit = finder.lit
		c.p.proc_lits[declaration] = lit
	}

	Param :: struct {
		name:     string,
		type:     string,
		variadic: bool,
		default:  ^ast.Expr,
		passed:   bool,
		arg:      ^ast.Expr, // the last one
		values:   Set,
	}
	params: [dynamic]Param
	if lit != nil && lit.type.params != nil {
		for field in lit.type.params.list {
			variadic := false
			if field.type != nil {
				_, variadic = field.type.derived_expr.(^ast.Ellipsis)
			}
			for name in field.names {
				param := Param {
					name     = strings.trim_prefix(source_text(callee_file, name), "$"),
					type     = source_text(callee_file, field.type),
					variadic = variadic,
					default  = field.default_value,
				}
				if strings.contains_rune(param.type, '$') {
					param.type = ""
				}
				append(&params, param)
			}
		}
	}

	everything: Set // what a procedure without an annotation gets
	position := 0
	for arg in call.args {
		value, param := arg, (^Param)(nil)
		if pair, ok := arg.derived_expr.(^ast.Field_Value); ok {
			value = pair.value
			for &candidate in params {
				if candidate.name == source_text(c.file, pair.field) {
					param = &candidate
				}
			}
		} else {
			if position < len(params) {
				param = &params[position]
				if !param.variadic {
					position += 1
				}
			}
		}
		if is_type_expr(c, value) {
			if param != nil {
				param.passed = true
			}
			continue
		}
		is_spread := call.ellipsis.kind == .Ellipsis && call.ellipsis.pos.offset < arg.pos.offset
		for values in eval_multi(c, value, param.type if param != nil && !param.variadic else "") {
			add(&everything, values[:])
			if param == nil {
				continue
			}
			param.passed = true
			param.arg = value
			if param.variadic && !is_spread {
				add(&param.values, temporary(c, call, values)[:])
			} else {
				add(&param.values, values[:])
			}
			if !param.variadic && !is_type_expr(c, value) {
				if _, is_call := value.derived_expr.(^ast.Call_Expr); is_call && param != &params[len(params) - 1] &&
				   len(call.args) == 1 {
					// `f(g())` passes all results of `g`.
					param = &params[position]
					position += 1
					continue
				}
				break
			}
		}
	}
	for &param in params {
		if !param.passed && param.default != nil &&
		   strings.has_prefix(source_text(callee_file, param.default), "context.") {
			param.values = load_context(c, source_text(callee_file, param.default)[len("context."):])
			if strings.has_suffix(source_text(callee_file, param.default), "allocator") {
				param.values = check_guards(c, param.values)
			}
		}
	}
	context_values := c.vars[c.blocks[c.block].ctx].reach
	append(&params, Param{name = "context", values = context_values})
	append(&params, Param{name = OUTSIDE_NAME, values = one({var = OUTSIDE})})
	append(&params, Param{name = UNKNOWN_NAME, values = one({var = OUTSIDE, target = UNKNOWN})})

	key := ""
	if entity != nil && entity.kind == .Procedure && entity.file >= 0 {
		key = strings.concatenate({entity.pkg, ".", entity.name}) if entity.pkg != "" else entity.name
		directory, _ := strings.replace_all(filepath.dir(c.p.semantics.files[entity.file]), "\\", "/")
		root, _ := strings.replace_all(c.p.odin_root, "\\", "/")
		for collection in ([]string{"base", "core", "vendor"}) {
			prefix := strings.concatenate({root, "/", collection, "/"})
			if strings.has_prefix(directory, prefix) {
				key = strings.concatenate({collection, ":", directory[len(prefix):], ".", entity.name})
			}
		}
	}
	annotation, annotated := c.p.annotations[key]
	if annotated && lit == nil {
		report(c, .Unverified, call.pos, "the declaration of `%s` was not found, its annotation is ignored", key)
		annotated = false
	}
	inferred := false
	missing := "has no annotation"
	// Exported files come first.
	if !annotated && lit != nil && lit.body != nil && entity.file < len(c.p.semantics.exported) {
		if lit not_in c.p.procs {
			add_procedure(c.p, entity.file, lit, is_dependency = true)
		}
		callee_procedure := c.p.procs[lit]
		check_proc(c.p, callee_procedure)
		callee_procedure.users[c.procedure.id] = {}
		annotation = callee_procedure.summary
		inferred = !callee_procedure.is_too_complex
		if !inferred {
			missing = "is too complex and has no annotation"
		}
	}

	if !annotated && !inferred {
		if key != "" {
			unverified(c, everything, call.pos, "`%s` %s", key, missing)
		} else {
			unverified(c, everything, call.pos, "it's not known which procedure `%s` calls", callee_text)
		}
		// Only Odin's own calling convention passes `context`.
		has_context := !strings.has_prefix(callee_type, "proc \"") || strings.has_prefix(callee_type, "proc \"odin")
		if has_context && !is_local(c, everything) {
			unverified(c, context_values, call.pos, "`%s` %s and gets `context`",
			           key if key != "" else callee_text, missing)
		}
		for &result in results {
			add(&result, {{var = OUTSIDE, target = UNKNOWN}})
		}
		return
	}

	find_param :: proc(params: []Param, name: string) -> ^Param {
		for &param in params {
			if param.name == name {
				return &param
			}
		}
		return nil
	}

	// The parameter must exist.
	follow_path :: proc(c: ^Checker, params: []Param, path: Path) -> Set {
		name, operations, is_address := split_path(path)
		values, places := follow(c, find_param(params, name).values, operations)
		return places if is_address else values
	}

	Result :: struct {
		name:      string, // empty when it has none
		type:      string,
		mentioned: bool,
	}
	declared: [dynamic]Result
	if lit.type.results != nil {
		for field in lit.type.results.list {
			type := source_text(callee_file, field.type)
			for name in field.names {
				append(&declared, Result{name = source_text(callee_file, name), type = type})
			}
			if len(field.names) == 0 {
				append(&declared, Result{type = type})
			}
		}
	}

	// Many flows share paths. When a store makes something here outdated, the procedure is walked again.
	Followed :: struct {
		values: Set,
		places: Set,
	}
	followed: map[Path]Followed

	sources := make([]Set, len(annotation.flows))
	for flow, i in annotation.flows {
		name, operations, is_address := split_path(flow.src)
		if name == NO_POINTERS {
			continue
		}
		param := find_param(params[:], name)
		if param == nil {
			report(c, .Unverified, call.pos, "annotation of `%s` uses unknown parameter `%s`", key, name)
			continue
		}
		if flow.src not_in followed {
			values, places := follow(c, param.values, operations)
			followed[flow.src] = {values, places}
		}
		sources[i] = followed[flow.src].places if is_address else followed[flow.src].values
	}

	for growth in annotation.growths {
		name, operations, _ := split_path(growth.path)
		param := find_param(params[:], name)
		if param == nil || !strings.contains_rune(operations, '^') {
			report(c, .Unverified, call.pos, "annotation of `%s` has wrong path `%s`", key, growth.path)
			continue
		}
		elements: Set
		for flow, i in annotation.flows {
			if strings.has_prefix(string(flow.dst), string(growth.path)) && len(flow.dst) > len(growth.path) &&
			   flow.dst[len(growth.path)] == '^' {
				add(&elements, sources[i][:])
			}
		}
		_, places := follow(c, param.values, operations)
		label := string(growth.path)
		if annotated && param.arg != nil {
			label = source_text(c.file, param.arg)
		}
		grow(c, places, follow_path(c, params[:], growth.allocator), elements, label, call.pos)
	}

	// Results have to be known before anything is stored to the memory they point to.
	for stores in ([]bool{false, true}) {
		for flow, flow_index in annotation.flows {
			dst_name, dst_operations, _ := split_path(flow.dst)
			if stores != strings.contains_rune(dst_operations, '^') {
				continue
			}
			values := sources[flow_index]
			result_index, is_result := 0, dst_name == "return"
			if strings.has_prefix(dst_name, "return.") {
				result_index, is_result = strconv.parse_int(dst_name[len("return."):], 10)
			}
			for result, i in declared {
				if result.name == dst_name {
					result_index, is_result = i, true
				}
			}
			start: Set
			if is_result && 0 <= result_index && result_index < min(len(results), len(declared)) {
				if !stores {
					declared[result_index].mentioned = true
					if strings.has_prefix(dst_operations, ".") {
						values = put_in_field(values, dst_operations[1:])
					}
					add(&results[result_index], values[:])
					continue
				}
				start = results[result_index]
			} else if param := find_param(params[:], dst_name); param != nil && stores {
				start = param.values
			} else {
				report(c, .Unverified, call.pos, "annotation of `%s` has wrong destination `%s`", key, flow.dst)
				continue
			}
			if flow.dst not_in followed {
				dst_values, dst_places := follow(c, start, dst_operations)
				followed[flow.dst] = {dst_values, dst_places}
			}
			store(c, followed[flow.dst].places, values, "", call.pos, flow.is_temporary)
		}
	}

	if annotated {
		for result, i in declared {
			is_guard := i == 0 && slice.contains(annotation.guards[:], "return")
			if !result.mentioned && !is_guard && has_pointers(c.p, result.type) {
				unverified(c, everything, call.pos, "annotation of `%s` doesn't say where result %d points to", key, i)
			}
		}
	}

	if inferred {
		for attribute in entity.attributes {
			if strings.has_prefix(attribute.name, "deferred_") {
				report(c, .Unverified, call.pos, "`%s` defers another procedure, which is not supported", key)
			}
		}
	}

	for path in annotation.guards {
		if path != "context.temp_allocator" && (path != "return" || len(results) == 0) {
			report(c, .Unverified, call.pos, "annotation of `%s` can't guard `%s`", key, path)
			continue
		}
		// `ignore = allocator == context.temp_allocator`
		excluded: Set
		exclude :: proc(c: ^Checker, excluded: ^Set, e: ^ast.Expr) {
			binary := ast.unparen_expr(e).derived_expr.(^ast.Binary_Expr) or_else nil
			if binary == nil {
				return
			}
			#partial switch binary.op.kind {
			case .Cmp_Or:
				exclude(c, excluded, binary.left)
				exclude(c, excluded, binary.right)
			case .Cmp_Eq:
				left, right := source_text(c.file, binary.left), source_text(c.file, binary.right)
				if left == "context.temp_allocator" {
					add(excluded, eval(c, binary.right)[:])
				} else if right == "context.temp_allocator" {
					add(excluded, eval(c, binary.left)[:])
				}
			}
		}
		for param in params {
			if param.arg != nil {
				exclude(c, &excluded, param.arg)
			}
		}
		guarded: Set
		if path != "return" {
			guarded = load_context(c, "temp_allocator")
			is_ignored := false
			for ref in guarded {
				is_ignored ||= contains_var(excluded, ref.var)
			}
			if is_ignored {
				continue
			}
			// An outer guard can release the memory even when this one is ignored.
			for ref in load_context(c, "temp_allocator") {
				outer := c.vars[ref.var]
				if len(outer.guarded) == 0 {
					continue
				}
				add(&guarded, outer.guarded[:])
				both: Set
				for item in excluded {
					if contains_var(outer.excluded, item.var) {
						add(&both, {item})
					}
				}
				excluded = both
			}
		}
		id, found := c.temp_ids[call]
		if !found {
			id = len(c.vars)
			c.temp_ids[call] = id
			var := Var{name = "temporary memory", block = c.block, death = c.block}
			append(&var.frees, Free {
				block    = c.block,
				from     = c.block,
				pos      = call.pos,
				end      = call.end.offset,
				deferred = true,
				sure     = true,
			})
			append(&c.vars, var)
			c.changed = true
		}
		add(&c.vars[id].guarded, guarded[:])
		c.vars[id].excluded = excluded
		if path == "return" {
			results[0] = one({var = id})
		} else {
			change_context(c, call.expr, "temp_allocator", one({var = id}))
		}
	}

	for alias in annotation.aliases {
		for temp in follow_path(c, params[:], alias.temp) {
			for other in follow_path(c, params[:], alias.other) {
				if temp.var == OUTSIDE || other.var == OUTSIDE {
					continue
				}
				temp_source, other_source := source_of(c, temp), source_of(c, other)
				if temp.var == other.var && (temp.target == other.target || temp.target == "" || other.target == "") {
					report(c, .Unverified, call.pos, "`%s` frees temporary memory and `%s` may be the same arena", key,
					       alias.other)
				} else if temp_source != "" && other_source != "" {
					extend_summary(c, &c.procedure.summary.aliases, Guarded_Alias{temp_source, other_source})
				}
			}
		}
	}

	is_reported := false
	for item in annotation.unverified {
		values: Set
		for value in follow_path(c, params[:], item.path) {
			// The slice made for variadic arguments is assumed not to be kept.
			if id, found := c.temp_ids[call]; found && id == value.var {
				add(&values, c.vars[id].reach[:])
			} else {
				add(&values, {value})
			}
		}
		values = add_temporary(c, values)
		if is_local(c, values) {
			is_reported = true
			report(c, .Unverified, call.pos, "`%s` could not be verified, %s(%d): %s", key,
			       filepath.base(item.pos.file), item.pos.line, item.text)
		}
		pass_unverified(c, values, item.pos, item.text)
	}

	if problem := annotation.problem; inferred && problem.text != "" && c.phase == .Report {
		if c.procedure.is_dependency {
			add_problem(c, problem.pos, problem.text)
		} else if !is_reported {
			report(c, .Unverified, call.pos, "`%s` could not be verified, %s(%d): %s", key,
			       filepath.base(problem.pos.file), problem.pos.line, problem.text)
		}
	}

	for freed in annotation.frees {
		name, operations, _ := split_path(freed.path)
		param := find_param(params[:], name)
		if param == nil {
			report(c, .Unverified, call.pos, "annotation of `%s` uses unknown parameter `%s`", key, name)
			continue
		}
		if call not_in c.freeing {
			c.freeing[call] = true
			c.changed = true
		}
		values := follow_path(c, params[:], freed.path)
		if contains_var(values, OUTSIDE) || len(values) == 0 {
			report(c, .Unverified, call.pos, "the freed arena is neither a local variable nor a parameter")
		}
		for value in values {
			if len(c.vars[value.var].guarded) > 0 {
				report(c, .Unverified, call.pos, "the freed arena is guarded, older temporary memory is lost too")
			}
		}

		is_last, returns := false, false
		for stmt in c.tail {
			if expr, ok := stmt.derived_stmt.(^ast.Expr_Stmt); ok {
				tail_call := ast.unparen_expr(expr.expr).derived_expr.(^ast.Call_Expr)
				is_last = tail_call == call || is_last && tail_call in c.freeing
			} else {
				returns = true
			}
		}
		if !is_last {
			text := "arenas can be freed only at the end of a block or `defer`"
			unverified(c, values, call.pos, "%s", text)
			if c.is_main {
				report(c, .Unverified, call.pos, "%s", text)
			}
			continue
		}
		free := Free {
			block  = BODY_BLOCK if returns else c.block,
			from   = c.block,
			pos    = call.pos,
			end    = call.end.offset,
			handle = type_of(c, param.arg) if operations == "" else "",
			sure   = freed.sure && len(values) == 1,
		}
		if c.deferred != nil {
			free.block, free.from, free.pos, free.deferred = c.defer_block, c.defer_block, c.deferred.pos, true
		}
		next_value: for value in values {
			if value.var == OUTSIDE {
				continue
			}
			var := &c.vars[value.var]
			free.field = value.target
			if var.source != "" && free.block != BODY_BLOCK && !c.is_main {
				unverified(c, one(value), call.pos, "%s is freed before the end of the procedure", var.name)
			}
			for &old in var.frees {
				if old.end == free.end && old.field == free.field {
					c.changed ||= old.sure && !free.sure
					old.sure &&= free.sure
					continue next_value
				}
			}
			append(&var.frees, free)
			c.changed = true
		}
	}
	return
}

walk_stmts :: proc(c: ^Checker, stmts: []^ast.Stmt) {
	previous := c.tail
	if c.deferred == nil {
		c.tail = find_tail(stmts)
	}
	for stmt in stmts {
		walk_stmt(c, stmt)
	}
	c.tail = previous
}

// The longest suffix made of calls and optionally the final `return`.
find_tail :: proc(stmts: []^ast.Stmt) -> []^ast.Stmt {
	start := len(stmts)
	#reverse for stmt, i in stmts {
		#partial switch n in stmt.derived_stmt {
		case ^ast.Return_Stmt:
			start = i
			continue
		case ^ast.Expr_Stmt:
			if _, is_call := ast.unparen_expr(n.expr).derived_expr.(^ast.Call_Expr); is_call {
				start = i
				continue
			}
		}
		break
	}
	return stmts[start:]
}

walk_stmt :: proc(c: ^Checker, stmt: ^ast.Stmt) {
	if stmt == nil || is_inactive(c.exported, stmt.pos.offset) {
		return
	}
	c.offset = stmt.pos.offset

	// Distributes results of `rhs` to `count` destinations.
	eval_list :: proc(c: ^Checker, rhs: []^ast.Expr, types: []string) -> []Set {
		values: [dynamic]Set
		for e, i in rhs {
			if len(rhs) == len(types) {
				append(&values, eval(c, e, types[i]))
			} else {
				append(&values, ..eval_multi(c, e))
			}
		}
		for len(values) < len(types) {
			append(&values, Set{}) // `ok` of `x.(T)` and `m[k]`
		}
		return values[:len(types)]
	}

	assign :: proc(c: ^Checker, place: Set, type: string, value: Set, e: ^ast.Expr, pos: tokenizer.Pos) {
		if type == "" || has_pointers(c.p, type) {
			is_call := false
			if e != nil {
				_, is_call = ast.strip_or_return_expr(e).derived_expr.(^ast.Call_Expr)
			}
			for ref in place {
				if !is_call {
					c.vars[ref.var].unknown_allocator = true
				} else if is_growing(c.p, type) && !slice.contains(c.vars[ref.var].known_allocators[:], ref.target) {
					append(&c.vars[ref.var].known_allocators, ref.target)
				}
			}
			store(c, place, value, type, pos)
		}
	}

	#partial switch n in stmt.derived_stmt {
	case ^ast.Branch_Stmt:
		add_exit(c, n.pos)

	case ^ast.Empty_Stmt, ^ast.Using_Stmt, ^ast.Import_Decl, ^ast.Foreign_Block_Decl,
	     ^ast.Foreign_Import_Decl:

	case ^ast.Expr_Stmt:
		eval_multi(c, n.expr)

	case ^ast.Tag_Stmt:
		walk_stmt(c, n.stmt)

	case ^ast.Block_Stmt:
		previous := enter_block(c, n)
		walk_stmts(c, n.stmts)
		c.block = previous

	case ^ast.Value_Decl:
		if !n.is_mutable {
			return
		}
		ids := make([]int, len(n.names))
		types := make([]string, len(n.names))
		for name, i in n.names {
			ids[i] = -1
			if entity := find_entity(c, name.pos.offset); entity != nil {
				ids[i] = declare(c, entity)
				types[i] = entity_type(c, entity)
			}
		}
		values := eval_list(c, n.values, types)
		for id, i in ids {
			if id < 0 || id == OUTSIDE {
				continue // `_` or a static variable, its initial value is constant
			}
			place: Set
			add(&place, {{var = id}})
			value := n.values[i] if len(n.values) == len(ids) else n.values[0] if len(n.values) > 0 else nil
			assign(c, place, types[i], values[i], value, n.names[i].pos)
		}

	case ^ast.Assign_Stmt:
		types := make([]string, len(n.lhs))
		for lhs, i in n.lhs {
			types[i] = type_of(c, lhs)
		}
		values := eval_list(c, n.rhs, types)
		for lhs, i in n.lhs {
			if ident, ok := lhs.derived_expr.(^ast.Ident); ok && ident.name == "_" {
				continue
			}
			value := n.rhs[i] if len(n.rhs) == len(n.lhs) else n.rhs[0]
			if index, ok := lhs.derived_expr.(^ast.Index_Expr); ok {
				if strings.has_prefix(resolve_type(c.p, type_of(c, index.expr)), "map[") {
					add(&values[i], eval(c, index.index)[:])
					grow(c, place_of(c, index.expr), load_context(c, "allocator"), values[i],
					     source_text(c.file, index.expr), n.pos)
					store(c, place_of(c, lhs), values[i], "", lhs.pos)
					continue
				}
			}
			root, field, depth := lhs, "", 0
			for {
				selector := root.derived_expr.(^ast.Selector_Expr) or_break
				root, field = selector.expr, selector.field.name
				depth += 1
			}
			if _, is_context := root.derived_expr.(^ast.Implicit); is_context {
				change_context(c, lhs, field, values[i], keep_old = depth > 1)
				continue
			}
			if selector, ok := lhs.derived_expr.(^ast.Selector_Expr); ok && selector.field.name == "allocator" {
				if type := type_of(c, selector.expr); is_growing(c.p, strings.trim_prefix(type, "^")) {
					// The memory it's going to allocate belongs to the allocator.
					array := place_of(c, selector.expr)
					if strings.has_prefix(type, "^") {
						array = put_in_field(load(c, array), "")
					}
					for ref in array {
						if !slice.contains(c.vars[ref.var].known_allocators[:], ref.target) {
							append(&c.vars[ref.var].known_allocators, ref.target)
						}
					}
					store(c, array, values[i], "", lhs.pos)
					continue
				}
			}
			place := place_of(c, lhs)
			if _, is_ident := lhs.derived_expr.(^ast.Ident); is_ident && n.op.kind == .Eq && len(place) == 1 &&
			   c.deferred == nil {
				add_replacement(c, place[0].var, "", n)
			}
			if selector, ok := lhs.derived_expr.(^ast.Selector_Expr); ok && n.op.kind == .Eq && len(place) == 1 &&
			   (c.deferred == nil || slice.contains(c.defer_stmts, stmt)) {
				// Parameters can't change, so `p.f` is always the same memory.
				if ident, is_ident := selector.expr.derived_expr.(^ast.Ident); is_ident {
					entity := find_entity(c, ident.pos.offset)
					if entity != nil && entity.kind == .Parameter && place[0].target == selector.field.name &&
					   string(c.vars[place[0].var].source) == ident.name {
						add_replacement(c, place[0].var, selector.field.name, n)
					}
				}
			}
			assign(c, place, types[i], values[i], value, lhs.pos)
		}

	case ^ast.If_Stmt:
		previous := enter_block(c, n)
		c.blocks[c.block].cond, c.blocks[c.block].body = n.cond, n.body.pos.offset
		walk_stmt(c, n.init)
		eval(c, n.cond)
		walk_stmt(c, n.body)
		walk_stmt(c, n.else_stmt)
		c.block = previous

	case ^ast.When_Stmt:
		// Declarations of the taken branch belong to the current block.
		for branch in ([]^ast.Stmt{n.body, n.else_stmt}) {
			if branch == nil || is_inactive(c.exported, branch.pos.offset) {
				continue
			}
			if block, ok := branch.derived_stmt.(^ast.Block_Stmt); ok {
				for inner in block.stmts {
					walk_stmt(c, inner)
				}
			} else {
				walk_stmt(c, branch)
			}
		}

	case ^ast.Return_Stmt:
		if len(n.results) == 0 {
			add_exit(c, n.pos)
			return // named results are checked when they are assigned
		}
		add_exit(c, n.pos, ALL_RESULTS)
		add_replacement(c, ALL_RESULTS, "", n)
		values := eval_list(c, n.results, c.result_types)
		for value, i in values {
			if has_pointers(c.p, c.result_types[i]) {
				pos := n.results[i].pos if len(n.results) == len(values) else n.pos
				good := check_lifetimes(c, {var = OUTSIDE}, c.result_types[i], value, pos, returned = true)
				add(&c.results[i], good[:])
			}
		}

	case ^ast.Defer_Stmt:
		if c.deferred != nil {
			walk_stmt(c, n.stmt)
			return
		}
		c.deferred = n
		c.defer_block = c.block
		previous := c.tail
		stmts := []^ast.Stmt{n.stmt}
		if block, ok := n.stmt.derived_stmt.(^ast.Block_Stmt); ok {
			stmts = block.stmts
		}
		c.tail, c.defer_stmts = find_tail(stmts), stmts
		walk_stmt(c, n.stmt)
		c.deferred = nil
		c.tail = previous

	case ^ast.For_Stmt:
		previous := enter_block(c, n)
		walk_stmt(c, n.init)
		eval(c, n.cond)
		walk_stmt(c, n.body)
		if n.post != nil {
			loop := enter_block(c, n.post) // it's skipped when the loop doesn't run
			walk_stmt(c, n.post)
			c.block = loop
		}
		c.block = previous

	case ^ast.Range_Stmt, ^ast.Inline_Range_Stmt:
		previous := enter_block(c, stmt)
		defer c.block = previous
		names: [dynamic]^ast.Expr
		expr: ^ast.Expr
		body: ^ast.Stmt
		if range, ok := n.(^ast.Range_Stmt); ok {
			walk_stmt(c, range.init)
			append(&names, ..range.vals)
			expr, body = range.expr, range.body
		} else {
			unroll := n.(^ast.Inline_Range_Stmt)
			append(&names, unroll.val0, unroll.val1)
			expr, body = unroll.expr, unroll.body
		}

		// `places` are where the elements are stored.
		places: Set
		iterator_results: []Set
		if _, is_call := ast.unparen_expr(expr).derived_expr.(^ast.Call_Expr); is_call && !is_type_expr(c, expr) {
			iterator_results = eval_multi(c, expr)
			if len(iterator_results) == 1 {
				places, iterator_results = iterator_results[0], nil
			}
		} else if !is_type_expr(c, expr) {
			t := resolve_type(c.p, type_of(c, expr))
			if strings.has_prefix(t, "^") {
				places = eval(c, expr)
				if !is_inline_array(resolve_type(c.p, t[1:])) {
					places = load(c, places)
				}
			} else if is_inline_array(t) {
				places = place_of(c, expr)
			} else {
				places = eval(c, expr)
				if t == "" {
					unverified(c, places, expr.pos, "the type of the iterated expression is not known")
				}
			}
		}

		for name, i in names {
			if name == nil {
				continue
			}
			ident := name
			unary, is_ref := name.derived_expr.(^ast.Unary_Expr)
			if is_ref {
				ident = unary.expr
			}
			entity := find_entity(c, ident.pos.offset)
			if entity == nil {
				continue // `_`
			}
			place: Set
			add(&place, {{var = declare(c, entity)}})
			if is_ref {
				c.vars[place[0].var].is_ref = true
				store(c, place, places, "", ident.pos)
				continue
			}
			value := load(c, places)
			if iterator_results != nil {
				value = iterator_results[i] if i < len(iterator_results) else nil
			}
			assign(c, place, entity_type(c, entity), value, nil, ident.pos)
		}
		walk_stmt(c, body)

	case ^ast.Switch_Stmt:
		previous := enter_block(c, n)
		walk_stmt(c, n.init)
		eval(c, n.cond)
		walk_stmt(c, n.body)
		c.block = previous

	case ^ast.Type_Switch_Stmt:
		previous := enter_block(c, n)
		defer c.block = previous
		tag := n.tag.derived_stmt.(^ast.Assign_Stmt)
		name, value := tag.lhs[0], tag.rhs[0]
		unary, is_ref := name.derived_expr.(^ast.Unary_Expr)
		if is_ref {
			name = unary.expr
		}
		values := eval(c, value)
		if resolve_type(c.p, type_of(c, value)) == "any" {
			values = values if is_ref else load(c, values)
		} else if is_ref {
			values = place_of(c, value)
		}
		if entity := find_entity(c, name.pos.offset); entity != nil {
			place: Set
			add(&place, {{var = declare(c, entity)}})
			c.vars[place[0].var].is_ref = is_ref
			store(c, place, values, "", name.pos)
			for clause in n.body.derived_stmt.(^ast.Block_Stmt).stmts {
				list := clause.derived_stmt.(^ast.Case_Clause).list
				c.vars[place[0].var].type = source_text(c.file, list[0]) if len(list) == 1 else type_of(c, value)
				walk_stmt(c, clause)
			}
			return
		}
		walk_stmt(c, n.body)

	case ^ast.Case_Clause:
		previous := enter_block(c, n)
		for e in n.list {
			eval(c, e)
		}
		walk_stmts(c, n.body)
		c.block = previous

	case:
		report(c, .Unverified, stmt.pos, "this statement is not supported")
	}
}
