package cases

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"

Node :: struct {
	next: ^Node,
	name: string,
	size: int,
}

last: ^Node

make_node :: proc(name: string, allocator := context.allocator) -> ^Node {
	n := new(Node, allocator)
	n.name = name
	return n
}

link :: proc(a, b: ^Node) {
	a.next = b
}

wrong_name :: proc(n: ^Node) -> ^Node {
	return n
}

unknown :: proc(n: ^Node) {
}

returned :: proc() -> ^Node {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	n := make_node("x", a)
	return n // ERROR
}

returned_field :: proc() -> (string, int) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	n := make_node("x", virtual.arena_allocator(&arena))
	if n.size > 0 {
		return "", n.size
	}
	n.name = strings.clone("y", virtual.arena_allocator(&arena))
	return n.name, 0 // ERROR
}

stored_outside :: proc(p: ^Node) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	n := make_node("x", a)
	last = n // ERROR
	p.next = n // ERROR
	n.next = p
	link(p, n) // ERROR
	link(n, p)
	m := make_node("y")
	m.next = n // ERROR
	p.size = n.size
}

named_result :: proc() -> (res: ^Node, ok: bool) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	res = make_node("x", a) // ERROR
	ok = true
	return
}

copied_out :: proc() -> string {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	s := strings.to_upper("hello", a)
	fmt.println(s, len(s))
	return strings.clone(s)
}

inner_block :: proc(names: []string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer virtual.arena_destroy(&arena)
	longest: string
	for name in names {
		defer free_all(a)
		upper := strings.to_upper(name, a)
		if len(upper) > len(longest) {
			longest = upper // ERROR
		}
		longest = name
	}
	fmt.println(longest)
}

cycle :: proc() {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	x := make_node("x", a)
	y := make_node("y", a)
	x.next = y
	y.next = x
	fmt.println(x.next.next.name)
}

two_arenas :: proc() {
	outer_arena, inner_arena: virtual.Arena
	outer := virtual.arena_allocator(&outer_arena)
	defer free_all(outer)
	x := make_node("x", outer)
	{
		inner := virtual.arena_allocator(&inner_arena)
		defer free_all(inner)
		y := make_node("y", inner)
		y.next = x
		x.next = y // ERROR
		z := y.next
		z.next = x
	}
	fmt.println(x.next)
}

// The store goes through a pointer kept in an inner arena.
through_pointer :: proc() {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n: ^Node
	{
		defer free_all(a)
		holder := new(^^Node, a)
		holder^ = &n
		holder^^ = make_node("x", a) // ERROR
	}
	fmt.println(n)
}

stack_buffer :: proc() -> []int {
	buffer: [1024]byte
	arena: mem.Arena
	mem.arena_init(&arena, buffer[:])
	xs := make([]int, 4, mem.arena_allocator(&arena))
	return xs // ERROR
}

short_buffer :: proc() {
	arena: mem.Arena
	{
		buffer: [1024]byte
		mem.arena_init(&arena, buffer[:]) // ERROR
	}
}

stack_pointer :: proc(p: ^Node) {
	n: Node
	p.next = &n // ERROR
	last = &n // ERROR
	q := &n
	q.next = p
}

static_storage :: proc() {
	@(static) kept: ^Node
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	kept = make_node("x", virtual.arena_allocator(&arena)) // ERROR
}

thread_local_storage :: proc() -> ^int {
	@(thread_local) kept: ^Node
	@(thread_local) number: int
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	kept = make_node("x", virtual.arena_allocator(&arena)) // ERROR
	return &number
}

// Initial values are constant, so they aren't on the stack.
static_literals :: proc(first: bool) -> []int {
	@(static) numbers := []int{1, 2}
	@(thread_local) others := []int{3, 4}
	if first {
		return numbers
	}
	others = []int{5, 6} // ERROR
	return others
}
