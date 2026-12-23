#+feature dynamic-literals
package main

import "base:runtime"
import "core:compress/deflate"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"

Node :: struct {
	next: ^Node,
	name: string,
}

State :: struct {
	items:     [dynamic]int,
	node:      ^Node,
	text:      string,
	allocator: mem.Allocator,
}

last: ^Node
convert: proc(text: string) -> cstring
names: map[string]int
numbers: [dynamic]int

// `main` has no caller, so everything about the temporary allocator is reported here.
main :: proc() {
	longest: string
	for i in 0 ..< 3 {
		text := fmt.tprintf("%d", i)
		longest = text // ERROR
		keep_node(&Node{name = text}) // ERROR
		unknown := convert(text) // UNVERIFIED
		fmt.println(unknown)
		free_all(context.temp_allocator)
	}
	fmt.println(longest)

	for i in 0 ..< 3 {
		text := fmt.tprint(i)
		frame() // UNVERIFIED
		fmt.println(text)
	}
	for {
		text := fmt.tprint("x")
		fmt.println(text)
		frame()
	}
}

frame :: proc() {
	defer free_all(context.temp_allocator)
	fmt.println(fmt.tprint("frame"))
}

frame_kept :: proc(state: ^State) -> string {
	defer free_all(context.temp_allocator)
	names[fmt.tprint("x")] = 1 // ERROR
	return fmt.tprint("x") // ERROR
}

keep_node :: proc(node: ^Node) {
	last = node
}

make_node :: proc(name: string) -> ^Node {
	node := new(Node)
	node.name = strings.clone(name)
	return node
}

returned :: proc() -> ^Node {
	arena: virtual.Arena
	context.allocator = virtual.arena_allocator(&arena)
	defer free_all(context.allocator)
	if arena.total_used == 0 {
		return make_node("x") // ERROR
	}
	return new(Node) // ERROR
}

// The previous `context` is used before the change and after the block with it.
scopes :: proc(cond: bool) -> (before, inner, after: ^Node) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	before = new(Node)
	if cond {
		context.allocator = virtual.arena_allocator(&arena)
		inner = new(Node) // ERROR
	}
	after = new(Node)
	context.allocator = virtual.arena_allocator(&arena)
	when ODIN_OS != .Unknown {
		context.allocator = runtime.default_context().allocator
	}
	after = new(Node)
	return
}

loops :: proc(xs: []int) -> (kept: ^Node) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	for x in xs {
		kept = new(Node)
		context.allocator = virtual.arena_allocator(&arena)
		if x == 0 {
			kept = new(Node) // ERROR
		}
	}
	return
}

deferred :: proc() {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	defer last = new(Node)
	context.allocator = virtual.arena_allocator(&arena)
	defer last = new(Node) // ERROR
}

whole_context :: proc() -> ^Node {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	saved := context
	context.allocator = virtual.arena_allocator(&arena)
	changed := context
	context = saved
	node := new(Node)
	context = changed
	if node == nil {
		return new(Node) // ERROR
	}
	return node
}

own_context :: proc "c" () -> ^Node {
	context = runtime.default_context()
	node := new(Node)
	arena: virtual.Arena
	context.allocator = virtual.arena_allocator(&arena)
	node.name = strings.clone("x") // ERROR
	virtual.arena_destroy(&arena)
	return node
}

temporary_as_default :: proc() -> ^Node {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	return make_node("x") // ERROR
}

// Arrays and maps without an allocator use the one from `context` where they grow.
growing :: proc() -> [dynamic]int {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	outer: [dynamic]int
	append(&outer, 1)
	inner: [dynamic]int
	given: [dynamic]int
	given.allocator = context.allocator
	made := make([dynamic]int)
	state: State
	context.allocator = virtual.arena_allocator(&arena)
	append(&inner, 1)
	append(&given, 1)
	append(&made, 1)
	append(&state.items, 1)
	switch len(made) {
	case 0:
		return inner // ERROR
	case 1:
		return state.items // ERROR
	case 2:
		return given
	case 3:
		return [dynamic]int{1} // ERROR
	}
	return made
}

add_item :: proc(state: ^State) {
	append(&state.items, 1)
}

growing_in_callee :: proc(from_caller: ^State) -> [dynamic]int {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	made := State{items = make([dynamic]int)}
	context.allocator = virtual.arena_allocator(&arena)
	empty: State
	add_item(&empty)
	add_item(from_caller) // UNVERIFIED
	append(&from_caller.items, 1) // UNVERIFIED
	from_caller.items = made.items
	return empty.items // ERROR
}

growing_global :: proc() {
	arena: virtual.Arena
	context.allocator = virtual.arena_allocator(&arena)
	defer free_all(context.allocator)
	append(&numbers, 1) // UNVERIFIED
	names["x"] = 1 // UNVERIFIED
}

add_global :: proc() {
	append(&numbers, 1)
}

growing_global_in_callee :: proc() {
	add_global()
	arena: virtual.Arena
	context.allocator = virtual.arena_allocator(&arena)
	defer free_all(context.allocator)
	add_global() // UNVERIFIED
}

builder :: proc() -> string {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	b: strings.Builder
	strings.write_string(&b, "x")
	return strings.to_string(b) // ERROR
}

unknown_callee :: proc(callback: proc(), contextless: proc "c" ()) {
	arena: virtual.Arena
	callback()
	context.allocator = virtual.arena_allocator(&arena)
	defer free_all(context.allocator)
	contextless()
	callback() // UNVERIFIED
}

runs_callback :: proc(callback: proc()) {
	callback()
}

unknown_in_callee :: proc(callback: proc()) {
	arena: virtual.Arena
	context.allocator = virtual.arena_allocator(&arena)
	defer free_all(context.allocator)
	runs_callback(callback) // UNVERIFIED
}

guarded :: proc() -> string {
	before := fmt.tprint("before")
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	inside := fmt.tprint("inside")
	last = &Node{} // ERROR
	last = new(Node, context.temp_allocator) // ERROR
	if before == "" {
		return inside // ERROR
	}
	return before
}

guarded_block :: proc(cond: bool) -> string {
	text := ""
	if cond {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		text = fmt.tprint("inside") // ERROR
	}
	text = fmt.tprint("outside")
	return text // ERROR
}

guarded_defer :: proc() {
	text: string
	defer fmt.println(text) // ERROR
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	defer fmt.println(text)
	text = fmt.tprint("x")
}

// Memory from before the guard is still valid in callers.
calls_guarded :: proc() -> string {
	text := fmt.tprint("x")
	guarded_defer()
	return text
}

guarded_alias :: proc() -> ^Node {
	temp := context.temp_allocator
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return new(Node, temp) // ERROR
}

nested_guards :: proc() -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	text: string
	{
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		text = fmt.tprint("x") // ERROR
	}
	text = fmt.tprint("x")
	return text // ERROR
}

free_under_guard :: proc() {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	free_all(context.temp_allocator) // UNVERIFIED
}

// The result is lost when `allocator` is the temporary allocator.
no_ignore :: proc(allocator := context.allocator) -> ^Node {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return new(Node, allocator)
}

with_ignore :: proc(allocator := context.allocator) -> ^Node {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	fmt.println(fmt.tprint("x"))
	return new(Node, allocator)
}

default_no_ignore :: proc() -> ^Node {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return new(Node)
}

passes_allocator :: proc(allocator: mem.Allocator) -> ^Node {
	return no_ignore(allocator)
}

collisions :: proc() {
	arena: virtual.Arena
	fmt.println(no_ignore())
	fmt.println(no_ignore(virtual.arena_allocator(&arena)))
	fmt.println(no_ignore(context.temp_allocator)) // UNVERIFIED
	fmt.println(passes_allocator(context.temp_allocator)) // UNVERIFIED
	fmt.println(with_ignore(context.temp_allocator))
	fmt.println(default_no_ignore())
	context.allocator = context.temp_allocator
	fmt.println(default_no_ignore()) // UNVERIFIED
}

@(deferred_none = own_guard_end)
own_guard :: proc() {
}

own_guard_end :: proc() {
	free_all(context.temp_allocator)
}

uses_own_guard :: proc() {
	own_guard() // UNVERIFIED
}

// It must not be confused with the type of `context`.
Context :: struct {
	allocator: ^int,
}

default_context_guarded :: proc "c" () -> ^Node {
	context = runtime.default_context()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return new(Node)
}

Holder :: struct {
	arena: virtual.Arena,
	node:  ^Node,
}

embedded_no_ignore :: proc(holder: ^Holder) -> ^Node {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return new(Node, virtual.arena_allocator(&holder.arena))
}

embedded_collision :: proc() {
	holder: Holder
	fmt.println(embedded_no_ignore(&holder))
	context.temp_allocator = virtual.arena_allocator(&holder.arena)
	fmt.println(embedded_no_ignore(&holder)) // UNVERIFIED
}

add_number :: proc(holder: ^Holder, xs: ^[dynamic]int) {
	context.allocator = virtual.arena_allocator(&holder.arena)
	append(xs, 1)
}

embedded_growing :: proc() -> [dynamic]int {
	holder: Holder
	xs: [dynamic]int
	add_number(&holder, &xs)
	return xs // ERROR
}

resizes_without_zeroing :: proc() {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	xs := make([dynamic]u8, 0, 4, a)
	non_zero_resize(&xs, 2)
	non_zero_reserve(&xs, 8)
	non_zero_append(&xs, 1)
	non_zero_append(&xs, "text")
}

returns_resized_without_zeroing :: proc() -> [dynamic]u8 {
	arena: virtual.Arena
	context.allocator = virtual.arena_allocator(&arena)
	defer free_all(context.allocator)
	xs: [dynamic]u8
	non_zero_resize(&xs, 2)
	return xs // ERROR
}

returns_reserved_without_zeroing :: proc() -> [dynamic]u8 {
	arena: virtual.Arena
	context.allocator = virtual.arena_allocator(&arena)
	defer free_all(context.allocator)
	xs: [dynamic]u8
	non_zero_reserve(&xs, 2)
	return xs // ERROR
}

appends_local_without_zeroing :: proc(allocator: mem.Allocator) -> [dynamic]^int {
	x: int
	xs := make([dynamic]^int, allocator)
	pointers := []^int{&x}
	non_zero_append(&xs, &x) // ERROR
	non_zero_append(&xs, ..pointers) // ERROR
	return xs
}

interns_with_unknown_allocator :: proc(intern: ^strings.Intern) {
	arena: virtual.Arena
	context.allocator = virtual.arena_allocator(&arena)
	defer free_all(context.allocator)
	strings.intern_get(intern, "x") // UNVERIFIED
}

returns_lazy_intern :: proc() -> strings.Intern {
	intern: strings.Intern
	arena: virtual.Arena
	context.allocator = virtual.arena_allocator(&arena)
	defer free_all(context.allocator)
	strings.intern_get(&intern, "x")
	return intern // ERROR
}

returns_interned :: proc() -> string {
	intern: strings.Intern
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	strings.intern_init(&intern, a, a)
	text, _ := strings.intern_get(&intern, "x") // UNVERIFIED
	return text // ERROR
}

returns_interned_cstring :: proc() -> cstring {
	intern: strings.Intern
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	strings.intern_init(&intern, a, a)
	text, _ := strings.intern_get_cstring(&intern, "x") // UNVERIFIED
	return text // ERROR
}

returns_inflated :: proc(data: []u8) -> [dynamic]u8 {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	output: [dynamic]u8
	deflate.decompress_zlib(&output, data, allocator = a)
	return output // ERROR
}
