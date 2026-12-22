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

// Indices of variables whose memory can be reached. Memory allocated from an arena belongs to the arena's variable.
Set :: [dynamic]int

// Stands for all memory which outlives the procedure: globals, `context` and everything reached by parameters.
OUTSIDE :: 0

// The block of everything which outlives the procedure, the parent of `BODY_BLOCK`.
OUTSIDE_BLOCK :: 0
BODY_BLOCK :: 1

Var :: struct {
	name:              string,
	type:              string,
	block:             int, // the variable must not point to memory released at the end of blocks inside of this one
	death:             int, // the block whose end releases memory of the variable
	reach:             Set, // what pointers stored in its memory point to
	is_ref:            bool, // `&v` in `for &v in xs`, `reach` is then where the variable itself is stored
	unknown_allocator: bool, // a dynamic array or map which may pick `context.allocator` when it grows
	frees:             [dynamic]Free,
}

Free :: struct {
	block: int, // the arena is released at its end
	pos:   tokenizer.Pos, // of the `defer`
	sure:  bool, // false when the call may release a different arena instead
}

Block :: struct {
	parent: int,
	end:    tokenizer.Pos,
}

Phase :: enum {
	Flow, // repeated until `reach` of all variables stops growing
	Frees, // collects `Var.frees`
	Report,
}

Checker :: struct {
	p:            ^Program,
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
	result_types: []string,
	block:        int, // the current one
	deferred:     ^ast.Defer_Stmt, // the outermost one being walked
	defer_block:  int,
	last_call:    ^ast.Call_Expr, // the last thing `deferred` does, the only place where an arena can be released
	is_unchecked: bool, // already reported
	diagnostics:  [dynamic]Diagnostic, // of this procedure
}

check_proc :: proc(p: ^Program, exported: ^tool_format.Exported_File, file: ^ast.File, lit: ^ast.Proc_Lit) {
	arena: virtual.Arena
	context.allocator = virtual.arena_allocator(&arena)
	defer virtual.arena_destroy(&arena)

	checker := Checker {
		p        = p,
		exported = exported,
		file     = file,
		lit      = lit,
		block    = BODY_BLOCK,
	}
	c := &checker
	append(&c.blocks, Block{parent = -1}, Block{parent = OUTSIDE_BLOCK, end = lit.body.end})
	append(&c.vars, Var{name = "memory outside of the procedure"})
	add(&c.vars[OUTSIDE].reach, {OUTSIDE})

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
					append(&c.vars, var)
				}
			}
			if len(field.names) == 0 {
				append(&types, type)
			}
		}
		c.result_types = types[:]
	}

	walk_body :: proc(c: ^Checker) {
		if body, ok := c.lit.body.derived.(^ast.Block_Stmt); ok {
			walk_stmts(c, body.stmts)
		} else {
			walk_stmt(c, c.lit.body)
		}
	}
	for {
		c.changed = false
		walk_body(c)
		if !c.changed {
			break
		}
	}
	c.phase = .Frees
	walk_body(c)
	c.phase = .Report
	walk_body(c)

	for d in c.diagnostics {
		append(&p.diagnostics, Diagnostic{d.kind, d.pos, strings.clone(d.text, p.allocator)})
	}
}

report :: proc(c: ^Checker, kind: Diagnostic_Kind, pos: tokenizer.Pos, format: string, args: ..any) {
	if c.phase != .Report {
		return
	}
	text := fmt.aprintf(format, ..args)
	for d in c.diagnostics {
		if d.pos.offset == pos.offset && d.text == text {
			return
		}
	}
	append(&c.diagnostics, Diagnostic{kind, pos, text})
}

add :: proc(set: ^Set, items: []int) -> (changed: bool) {
	for item in items {
		if !slice.contains(set[:], item) {
			append(set, item)
			changed = true
		}
	}
	return
}

is_local :: proc(set: Set) -> bool {
	for item in set {
		if item != OUTSIDE {
			return true
		}
	}
	return false
}

// What can be read through pointers to `places`.
load :: proc(c: ^Checker, places: Set) -> (values: Set) {
	for place in places {
		add(&values, c.vars[place].reach[:])
	}
	return
}

is_allocator :: proc(type: string) -> bool {
	return type == "Allocator" || strings.has_suffix(type, ".Allocator")
}

// Checks that `values` can be stored to `places` and records it.
store :: proc(c: ^Checker, places, values: Set, pos: tokenizer.Pos) {
	for place in places {
		check_lifetimes(c, place, c.vars[place].type, values, pos)
		if place != OUTSIDE && add(&c.vars[place].reach, values[:]) {
			c.changed = true
		}
	}
}

// Reports `values` which may be released while memory of `holder` still exists.
check_lifetimes :: proc(c: ^Checker, holder: int, type: string, values: Set, pos: tokenizer.Pos, returned := false) {
	if c.phase != .Report {
		return
	}
	for value in values {
		if value == OUTSIDE {
			continue
		}
		survives :: proc(c: ^Checker, holder, block: int, pos: tokenizer.Pos) -> bool {
			// Memory of `holder` survives the end of `block` when it was created before `block`.
			for b := c.blocks[block].parent; b != c.vars[holder].block; b = c.blocks[b].parent {
				if b < 0 {
					return false
				}
			}
			// Unless `holder` is an arena released there too. The `defer` must precede the store, otherwise the block
			// could be left before the `defer` is reached.
			for free in c.vars[holder].frees {
				if free.sure && free.block == block && free.pos.offset < pos.offset {
					return false
				}
			}
			return true
		}

		ends, line := "", 0
		// Allocators stay usable after their arena is released.
		if !is_allocator(type) {
			for free in c.vars[value].frees {
				if survives(c, holder, free.block, pos) {
					ends, line = "is freed by `defer`", free.pos.line
					break
				}
			}
		}
		if ends == "" && survives(c, holder, c.vars[value].death, pos) {
			ends, line = "goes out of scope", c.blocks[c.vars[value].death].end.line
		}
		if ends == "" {
			continue
		}
		subject := "the returned value" if returned else c.vars[holder].name
		report(c, .Error, pos, "%s may point to %s, which %s on line %d", subject, c.vars[value].name, ends, line)
	}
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
	type := c.p.semantics.types[entity.type]
	return "" if strings.contains_rune(type, '$') else type
}

// The variable of the declaration at `offset`, created in the current block when it's new.
declare :: proc(c: ^Checker, entity: ^tool_format.Entity) -> int {
	if entity.file != c.exported.file || entity.offset < c.lit.pos.offset || entity.offset >= c.lit.end.offset {
		return OUTSIDE
	}
	for attribute in entity.attributes {
		if attribute.name == "static" {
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
			add(&var.reach, {OUTSIDE})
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
	add(&place, {id})
	return
}

enter_block :: proc(c: ^Checker, node: ^ast.Node) -> (previous: int) {
	previous = c.block
	id, found := c.block_ids[node]
	if !found {
		id = len(c.blocks)
		c.block_ids[node] = id
		append(&c.blocks, Block{parent = c.block, end = node.end})
	}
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
		return "Context"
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
		add(&place, {OUTSIDE})
		return

	case ^ast.Deref_Expr:
		return eval(c, n.expr)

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
				add(&place, c.vars[id].reach[:])
			} else {
				add(&place, {id})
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
			place = eval(c, n.expr)
			type_name = t[1:]
			t = resolve_type(c.p, type_name)
		} else {
			place = place_of(c, n.expr)
		}
		is_direct := t == "Context" || t == "any" || entity == nil && t != "" // swizzling
		if entity != nil && entity.file >= 0 && !is_direct {
			// The type's definition isn't exported when its name isn't used, and it's abbreviated when it has many
			// fields. But it's known where the field is declared.
			if file := load_file(c.p, c.p.semantics.files[entity.file]); file != nil {
				short_name := type_name[strings.last_index_byte(type_name, '.') + 1:]
				for decl in file.decls {
					value_decl := decl.derived_stmt.(^ast.Value_Decl) or_continue
					if value_decl.pos.offset <= entity.offset && entity.offset < value_decl.end.offset {
						is_direct = source_text(file, value_decl.names[0]) == short_name
					}
				}
			}
		}
		if strings.has_prefix(t, "struct {") {
			for field in split_list(t[len("struct {"):len(t) - 1]) {
				is_direct ||= strings.trim_space(field[:max(strings.index_byte(field, ':'), 0)]) == n.field.name
			}
		}
		if !is_direct && is_local(place) {
			// The field may be reached through another pointer.
			report(c, .Unverified, n.field.pos, "cannot tell where the field `%s` is stored", n.field.name)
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
			place = eval(c, base)
			if t = resolve_type(c.p, t[1:]); !is_inline_array(t) && !strings.has_prefix(t, "matrix[") {
				place = load(c, place)
			}
			return
		}
		if is_inline_array(t) || strings.has_prefix(t, "matrix[") {
			return place_of(c, base)
		}
		place = eval(c, base)
		if element_type(c.p, t) == "" && is_local(place) {
			report(c, .Unverified, base.pos, "the type of the indexed expression is not known")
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
	defer if type != "" && !has_pointers(c.p, type) {
		values = nil
	}

	check_cast :: proc(c: ^Checker, type: string, values: Set, pos: tokenizer.Pos) {
		if is_local(values) && !has_pointers(c.p, type) {
			report(c, .Unverified, pos, "a pointer is hidden by the conversion to `%s`", type)
		}
	}

	switch n in e.derived_expr {
	case ^ast.Ident:
		entity := find_entity(c, n.pos.offset)
		if entity == nil || entity.kind == .Variable || entity.kind == .Parameter || entity.kind == .Field {
			values = load(c, place_of(c, e))
		}
		if c.deferred != nil && entity != nil && !is_allocator(entity_type(c, entity)) {
			for value in values {
				for free in c.vars[value].frees {
					if free.block == c.defer_block && c.deferred.pos.offset < free.pos.offset {
						report(c, .Error, n.pos, "`%s` may point to %s, which is already freed by `defer` on line %d",
						       n.name, c.vars[value].name, free.pos.line)
					}
				}
			}
		}

	case ^ast.Selector_Expr:
		entity := find_entity(c, n.field.pos.offset)
		if entity == nil || entity.kind == .Variable || entity.kind == .Field {
			values = load(c, place_of(c, e))
		}

	case ^ast.Implicit, ^ast.Index_Expr, ^ast.Matrix_Index_Expr, ^ast.Deref_Expr:
		values = load(c, place_of(c, e))

	case ^ast.Paren_Expr:
		values = eval(c, n.expr, expected)

	case ^ast.Unary_Expr:
		if n.op.kind != .And {
			values = eval(c, n.expr)
			return
		}
		values = place_of(c, n.expr)
		// Allocators may point to arenas released before the allocator itself, see `check_lifetimes`.
		for i in 0 ..< len(values) {
			if is_allocator(c.vars[values[i]].type) {
				add(&values, c.vars[values[i]].reach[:])
			}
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
			} else if t == "" && is_local(values) {
				report(c, .Unverified, n.expr.pos, "the type of the sliced expression is not known")
			}
		}

	case ^ast.Comp_Lit:
		t := type if type != "" else expected
		resolved := resolve_type(c.p, t)
		elem := element_type(c.p, t)
		for item in n.elems {
			item_type, value := elem, item
			if pair, ok := item.derived_expr.(^ast.Field_Value); ok {
				value = pair.value
				if strings.has_prefix(resolved, "map[") {
					add(&values, eval(c, pair.field)[:])
				} else if elem == "" {
					item_type = type_of(c, pair.field)
				}
			}
			add(&values, eval(c, value, item_type)[:])
		}
		if len(n.elems) == 0 {
			return
		}
		if strings.has_prefix(resolved, "[]") {
			values = temporary(c, n, values)
		} else if is_growing(c.p, t) {
			if is_local(values) {
				report(c, .Unverified, n.pos, "the literal allocates from `context.allocator`")
			}
			add(&values, {OUTSIDE})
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
		check_cast(c, type, values, n.pos)

	case ^ast.Auto_Cast:
		values = eval(c, n.expr, expected)
		if expected != "" {
			check_cast(c, expected, values, n.pos)
		}

	case ^ast.Or_Else_Expr, ^ast.Or_Return_Expr, ^ast.Or_Branch_Expr, ^ast.Call_Expr:
		if call, ok := n.(^ast.Call_Expr); ok && is_type_expr(c, call.expr) {
			for arg in call.args {
				add(&values, eval(c, arg, type)[:])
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
		if is_local(values) {
			report(c, .Unverified, n.pos, "calls with `->` are not supported")
		}
		values = nil
		add(&values, {OUTSIDE})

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
		if returns && len(c.result_types) > 0 {
			type := c.result_types[len(c.result_types) - 1]
			if has_pointers(c.p, type) {
				check_lifetimes(c, OUTSIDE, type, results[last], e.pos, returned = true)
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
			return eval_call(c, n)
		}
	}
	results := make([]Set, 1)
	results[0] = eval(c, e, expected)
	return results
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
			if entity.pkg == "intrinsics" && is_local(values) {
				report(c, .Unverified, call.pos, "intrinsic `%s` is not supported", entity.name)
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
	if callee_file != nil {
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
		   strings.has_prefix(source_text(callee_file, param.default), "context") {
			add(&param.values, {OUTSIDE})
		}
	}

	key := ""
	if entity != nil && entity.kind == .Procedure && entity.file >= 0 {
		key = strings.concatenate({entity.pkg, ".", entity.name})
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

	if !annotated {
		if is_local(everything) {
			if key != "" {
				report(c, .Unverified, call.pos, "`%s` has no annotation", key)
			} else {
				report(c, .Unverified, call.pos, "it's not known which procedure `%s` calls", callee_text)
			}
		}
		for &result in results {
			add(&result, {OUTSIDE})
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

	// Results have to be known before anything is stored to the memory they point to.
	for stores in ([]bool{false, true}) {
		for flow in annotation.flows {
			if stores != (flow.dst.derefs > 0) {
				continue
			}
			values: Set
			if flow.src.name == "{}" {
				// no pointers
			} else if strings.has_prefix(flow.src.name, "context.") {
				add(&values, {OUTSIDE})
			} else if param := find_param(params[:], flow.src.name); param != nil {
				add(&values, param.values[:])
			} else {
				report(c, .Unverified, call.pos, "annotation of `%s` uses unknown parameter `%s`", key, flow.src.name)
			}
			for _ in 0 ..< flow.src.derefs {
				values = load(c, values)
			}

			result_index, is_result := 0, flow.dst.name == "return"
			if strings.has_prefix(flow.dst.name, "return.") {
				result_index, is_result = strconv.parse_int(flow.dst.name[len("return."):], 10)
			}
			for result, i in declared {
				if result.name == flow.dst.name {
					result_index, is_result = i, true
				}
			}
			places: Set
			if is_result && 0 <= result_index && result_index < min(len(results), len(declared)) {
				if !stores {
					declared[result_index].mentioned = true
					add(&results[result_index], values[:])
					continue
				}
				places = results[result_index]
			} else if param := find_param(params[:], flow.dst.name); param != nil && stores {
				places = param.values
				if flow.dst.derefs == 2 && is_local(values) && !has_known_allocator(c, param.arg) {
					report(c, .Unverified, call.pos, "the allocator used by `%s` is not known",
					       source_text(c.file, param.arg))
				}
			} else {
				report(c, .Unverified, call.pos, "annotation of `%s` has wrong destination `%s`", key, flow.dst.name)
				continue
			}
			for _ in 1 ..< flow.dst.derefs {
				places = load(c, places)
			}
			store(c, places, values, call.pos)
		}
	}

	if is_local(everything) {
		for result, i in declared {
			if !result.mentioned && has_pointers(c.p, result.type) {
				report(c, .Unverified, call.pos, "annotation of `%s` doesn't say where result %d points to", key, i)
			}
		}
	}

	for name in annotation.frees {
		param := find_param(params[:], name)
		if param == nil {
			report(c, .Unverified, call.pos, "annotation of `%s` uses unknown parameter `%s`", key, name)
			continue
		}
		if c.last_call != call {
			report(c, .Unverified, call.pos, "arenas can be freed only by the last call of a `defer`")
			continue
		}
		if slice.contains(param.values[:], OUTSIDE) || len(param.values) == 0 {
			report(c, .Unverified, call.pos, "the freed arena is not a local variable")
		}
		if c.phase != .Frees {
			continue
		}
		for id in param.values {
			if id != OUTSIDE {
				append(&c.vars[id].frees, Free{c.defer_block, c.deferred.pos, len(param.values) == 1})
			}
		}
	}
	return
}

// Whether `e` is a dynamic array or map (or a pointer to it) which was created with an explicit allocator.
has_known_allocator :: proc(c: ^Checker, e: ^ast.Expr) -> bool {
	inner := ast.unparen_expr(e)
	if unary, ok := inner.derived_expr.(^ast.Unary_Expr); ok && unary.op.kind == .And {
		inner = ast.unparen_expr(unary.expr)
	}
	ident := inner.derived_expr.(^ast.Ident) or_return
	entity := find_entity(c, ident.pos.offset)
	if entity == nil || !is_growing(c.p, entity_type(c, entity)) {
		return false
	}
	var := c.vars[declare(c, entity)]
	return !var.unknown_allocator && len(var.reach) > 0
}

walk_stmts :: proc(c: ^Checker, stmts: []^ast.Stmt) {
	for stmt in stmts {
		walk_stmt(c, stmt)
	}
}

walk_stmt :: proc(c: ^Checker, stmt: ^ast.Stmt) {
	if stmt == nil || is_inactive(c.exported, stmt.pos.offset) {
		return
	}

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
		if is_growing(c.p, type) {
			is_call := false
			if e != nil {
				_, is_call = ast.strip_or_return_expr(e).derived_expr.(^ast.Call_Expr)
			}
			if !is_call {
				for id in place {
					c.vars[id].unknown_allocator = true
				}
			}
		}
		if type == "" || has_pointers(c.p, type) {
			store(c, place, value, pos)
		}
	}

	#partial switch n in stmt.derived_stmt {
	case ^ast.Empty_Stmt, ^ast.Branch_Stmt, ^ast.Using_Stmt, ^ast.Import_Decl, ^ast.Foreign_Block_Decl,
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
			if id < 0 {
				continue // `_`
			}
			place: Set
			add(&place, {id})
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
					if is_local(values[i]) && !has_known_allocator(c, index.expr) {
						report(c, .Unverified, n.pos, "the allocator used by `%s` is not known",
						       source_text(c.file, index.expr))
					}
					store(c, place_of(c, lhs), values[i], lhs.pos)
					continue
				}
			}
			place := place_of(c, lhs)
			root := lhs
			for {
				selector := root.derived_expr.(^ast.Selector_Expr) or_break
				root = selector.expr
			}
			if _, is_context := root.derived_expr.(^ast.Implicit); is_context && is_local(values[i]) {
				report(c, .Unverified, lhs.pos, "changes of `context` are not supported")
				continue
			}
			assign(c, place, types[i], values[i], value, lhs.pos)
		}

	case ^ast.If_Stmt:
		previous := enter_block(c, n)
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
				walk_stmts(c, block.stmts)
			} else {
				walk_stmt(c, branch)
			}
		}

	case ^ast.Return_Stmt:
		values := eval_list(c, n.results, c.result_types)
		if len(n.results) == 0 {
			return // named results are checked when they are assigned
		}
		for value, i in values {
			if has_pointers(c.p, c.result_types[i]) {
				pos := n.results[i].pos if len(n.results) == len(values) else n.pos
				check_lifetimes(c, OUTSIDE, c.result_types[i], value, pos, returned = true)
			}
		}

	case ^ast.Defer_Stmt:
		if c.deferred != nil {
			walk_stmt(c, n.stmt)
			return
		}
		c.deferred = n
		c.defer_block = c.block
		last := n.stmt
		if block, ok := last.derived_stmt.(^ast.Block_Stmt); ok && len(block.stmts) > 0 {
			last = block.stmts[len(block.stmts) - 1]
		}
		if expr, ok := last.derived_stmt.(^ast.Expr_Stmt); ok {
			c.last_call, _ = ast.unparen_expr(expr.expr).derived_expr.(^ast.Call_Expr)
		}
		walk_stmt(c, n.stmt)
		c.deferred = nil
		c.last_call = nil

	case ^ast.For_Stmt:
		previous := enter_block(c, n)
		walk_stmt(c, n.init)
		eval(c, n.cond)
		walk_stmt(c, n.body)
		walk_stmt(c, n.post)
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
				if t == "" && is_local(places) {
					report(c, .Unverified, expr.pos, "the type of the iterated expression is not known")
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
			add(&place, {declare(c, entity)})
			if is_ref {
				c.vars[place[0]].is_ref = true
				store(c, place, places, ident.pos)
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
			add(&place, {declare(c, entity)})
			c.vars[place[0]].is_ref = is_ref
			store(c, place, values, name.pos)
			for clause in n.body.derived_stmt.(^ast.Block_Stmt).stmts {
				list := clause.derived_stmt.(^ast.Case_Clause).list
				c.vars[place[0]].type = source_text(c.file, list[0]) if len(list) == 1 else type_of(c, value)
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
