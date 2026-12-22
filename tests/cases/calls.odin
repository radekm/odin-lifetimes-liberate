package calls

import "core:fmt"
import "core:mem"
import "core:mem/virtual"

Node :: struct {
	next:  ^Node,
	name:  string,
	items: [dynamic]^Node,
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

next :: proc(n: ^Node) -> ^Node {
	return n.next
}

results :: proc() -> (^Node, ^Node) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	x := make_node("x", a)
	y := make_node("y")
	return x, y // ERROR
}

stores :: proc(p: ^Node) -> ^Node {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	x := make_node("x", a)
	link(x, p)
	link(p, x) // ERROR
	return next(x)
}

inner_node :: proc() -> ^Node {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	x := make_node("x", a)
	link(x, make_node("y", a))
	return next(x) // ERROR
}

keep :: proc(n: ^Node) {
	last = n
}

keep_indirectly :: proc(n: ^Node) {
	keep(n)
}

globals :: proc() {
	n: Node
	keep(&n) // ERROR
	keep_indirectly(&n) // ERROR
	keep(last)
}

// The annotation says that it stores `n` to a global.
register :: proc(n: ^Node) {
}

registered :: proc() {
	n: Node
	register(&n) // ERROR
}

deep_store :: proc(n: ^Node, value: ^Node) {
	n.next.next.next.next.next = value
}

deep_load :: proc(n: ^Node) -> ^Node {
	return n.next.next.next.next.next.next
}

deep :: proc() -> ^Node {
	a, b, value: Node
	a.next = &b
	b.next = &a
	deep_store(&a, &value)
	return deep_load(&a) // ERROR
}

deep_outside :: proc() {
	n, value: Node
	n.next = last
	deep_store(&n, &value) // ERROR
	last = deep_load(&n)
}

// Both parameters may be the same node.
store_and_load :: proc(a, b, value: ^Node) -> ^Node {
	a.next = value
	return b.next
}

aliases :: proc() -> ^Node {
	n, value: Node
	return store_and_load(&n, &n, &value) // ERROR
}

swap :: proc(a, b: ^^Node) {
	a^, b^ = b^, a^
}

swapped :: proc() -> ^Node {
	n: Node
	a, b: ^Node
	a = &n
	swap(&a, &b)
	return b // ERROR
}

even :: proc(n: ^Node, count: int) -> ^Node {
	return n if count == 0 else odd(n, count - 1)
}

odd :: proc(n: ^Node, count: int) -> ^Node {
	if count == 0 {
		return last
	}
	return even(n, count - 1)
}

endless :: proc(n: ^Node) -> ^Node {
	return endless(n.next)
}

recursion :: proc() -> ^Node {
	n: Node
	if last == nil {
		return even(&n, 3) // ERROR
	}
	if last.next == nil {
		return endless(&n)
	}
	return odd(&n, 3) // ERROR
}

named :: proc(n: ^Node) -> (first: ^Node, second: ^Node) {
	second = n
	return
}

named_results :: proc() -> ^Node {
	n: Node
	first, second := named(&n)
	if first == nil {
		return first
	}
	return second // ERROR
}

find :: proc(n: ^Node) -> (^Node, bool) {
	return n.next, n.next != nil
}

pass_failure :: proc(n: ^Node) -> (res: ^Node, ok: bool) {
	return find(n) or_return, true
}

failure :: proc() -> ^Node {
	a, b: Node
	a.next = &b
	res, _ := pass_failure(&a)
	return res // ERROR
}

wrap :: proc(allocator: mem.Allocator) -> mem.Allocator {
	return allocator
}

wrapped :: proc() -> ^Node {
	arena: virtual.Arena
	a := wrap(virtual.arena_allocator(&arena))
	defer free_all(a)
	return make_node("x", a) // ERROR
}

keep_value :: proc(value: any) {
	@(static) kept: any
	kept = value
}

values :: proc() {
	i: int
	keep_value(i) // ERROR
}

call_back_values :: proc(callback: proc(value: any), values: ..any) {
	callback(values[0])
}

// The slice made for `values` isn't considered, but the pointer in it is.
unknown_values :: proc() {
	i: int
	call_back_values(keep_value, i, "x")
	call_back_values(keep_value, &i) // UNVERIFIED
}

variadic :: proc(nodes: ..^Node) -> ^Node {
	return nodes[0]
}

variadics :: proc() -> ^Node {
	n: Node
	return variadic(last, &n) // ERROR
}

generic :: proc(xs: []$T) -> T {
	return xs[0]
}

generics :: proc() -> ^Node {
	n: Node
	xs := [1]^Node{&n}
	_ = generic([]int{1})
	return generic(xs[:]) // ERROR
}

keep_int :: proc(n: ^int) {
	@(static) kept: ^int
	kept = n
}

keep_any :: proc{keep, keep_int}

groups :: proc() {
	i: int
	keep_any(&i) // ERROR
}

// Different instantiations call different procedures.
keep_generic :: proc(x: ^$T) {
	keep_any(x)
}

ambiguous :: proc() {
	n: Node
	i: int
	keep_generic(&n) // UNVERIFIED
	keep_generic(&i) // UNVERIFIED
	keep_generic(last)
}

push :: proc(xs: ^[dynamic]^Node, x: ^Node) {
	append(xs, x)
}

push_indirectly :: proc(xs: ^[dynamic]^Node, x: ^Node) {
	push(xs, x)
}

growing :: proc() -> ^Node {
	n: Node
	unknown_allocator: [dynamic]^Node
	push_indirectly(&unknown_allocator, last)
	push_indirectly(&unknown_allocator, &n) // UNVERIFIED

	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	known := make([dynamic]^Node, virtual.arena_allocator(&arena))
	push(&known, &n)
	outside := make([dynamic]^Node)
	push_indirectly(&outside, &n) // ERROR
	return known[0] // ERROR
}

add_item :: proc(parent, n: ^Node) {
	append(&parent.items, n)
}

unknown_items :: proc() {
	a, b: Node
	add_item(last, last)
	add_item(&a, &b) // UNVERIFIED
}

call_back :: proc(callback: proc(n: ^Node), n: ^Node) {
	callback(n)
}

call_back_indirectly :: proc(n: ^Node) {
	call_back(keep, n.next)
}

not_understood :: proc() {
	a, b, c: Node
	call_back(keep, last)
	call_back(keep, &a) // UNVERIFIED
	call_back_indirectly(&b)
	c.next = &a
	call_back_indirectly(&c) // UNVERIFIED
}
