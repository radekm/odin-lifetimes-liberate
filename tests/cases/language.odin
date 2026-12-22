package cases

import "core:fmt"
import "core:mem/virtual"
import "core:strings"

Pair :: struct {
	left, right: ^int,
}

Variant :: union {
	int,
	^int,
}

Base :: struct {
	link: ^int,
}

Derived :: struct {
	using base: ^Base,
}

literals :: proc(a: virtual.Arena) -> (Pair, []int) {
	arena := a
	p := new(int, virtual.arena_allocator(&arena))
	if p^ == 1 {
		return {left = p}, nil // ERROR
	}
	if p^ == 2 {
		return {nil, p}, nil // ERROR
	}
	return Pair{}, make([]int, p^)
}

arrays :: proc() -> []^int {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	fixed: [4]^int
	fixed[0] = new(int, a)
	outside := make([]^int, 4)
	outside[0] = fixed[0] // ERROR
	for p, i in fixed {
		outside[i] = p // ERROR
	}
	for &p in fixed {
		p = nil
	}
	for &p in outside {
		p = fixed[1] // ERROR
	}
	copy(outside, fixed[:]) // ERROR
	return outside
}

dynamic_arrays :: proc(names: []string) -> [dynamic]string {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)

	inside := make([dynamic]string, a)
	append(&inside, strings.to_upper("x", a))
	append(&inside, "a", "b")
	alias := inside
	outside := make([dynamic]string)
	append(&outside, "x", names[0])
	append(&outside, inside[0]) // ERROR
	append(&outside, alias[0]) // ERROR
	append(&outside, "x", pop(&alias)) // ERROR

	unknown_allocator: [dynamic]string
	append(&unknown_allocator, "x")
	append(&unknown_allocator, inside[0]) // UNVERIFIED
	if len(outside) == 0 {
		return inside // ERROR
	}
	return outside
}

maps :: proc() {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	s := strings.to_upper("x", a)
	inside := make(map[string]string, 16, a)
	inside[s] = s
	outside := make(map[string]int)
	outside["y"] = 1
	outside[s] = 1 // ERROR
	zero: map[string]int
	zero[s] = 1 // UNVERIFIED
	for key, value in inside {
		outside[key] = len(value) // ERROR
	}
}

switches :: proc(p: ^^int) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	v: Variant = new(int, a)
	switch x in v {
	case int:
		fmt.println(x)
	case ^int:
		p^ = x // ERROR
	}
	i: any = new(int, a)^
	fmt.println(i)
	switch {
	case p == nil:
		q := p^
		q = new(int, a)
	}
	r := new(int, a) if p == nil else p^
	p^ = r // ERROR
}

fields :: proc(d: ^Derived) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	copied := new(Derived, a)
	copied.base = d.base
	copied.link = new(int, a) // ERROR
	d.link = nil
}

unpacking :: proc() -> (res: ^int, ok: bool) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	x, err := new(int, a)
	if err != nil {
		return nil, false
	}
	y := new(int, a) or_else nil
	z, w := x, y
	z, w = w, z
	return z, true // ERROR
}

split :: proc(text: string) -> string {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	parts := strings.split(text, ",", virtual.arena_allocator(&arena))
	for part in parts {
		if part != "" {
			return strings.trim_space(part)
		}
	}
	return ""
}

calls :: proc(callback: proc(n: ^Node)) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	n := make_node("x", a)
	unknown(n)
	callback(n) // UNVERIFIED
	callback(nil)
	unknown(make_node("x"))
	wrong_name(n) // UNVERIFIED
	hidden := int(uintptr(n)) // UNVERIFIED
	fmt.println(hidden)
	context.allocator = a // UNVERIFIED
}

spread :: proc(out: ^[dynamic]byte, loc := #caller_location) {
	buffer: [4]byte
	append(out, ..buffer[:2], loc = loc)
}

last: any

conversion_to_any :: proc(out: ^[2]any) {
	i: int
	last = i // ERROR
	out[0] = out[1]
	kept: any = i
	fmt.println(kept)
	out[1] = kept // ERROR
	last = transmute(any)Raw_Any{nil, int}
	last = Raw_Any{kept.data, kept.id}.data // ERROR
}

Raw_Any :: struct {
	data: rawptr,
	id:   typeid,
}

ternary :: proc(cond: bool) -> ^int {
	i: int
	return nil if cond else &i // ERROR
}

temporaries :: proc(n: ^Node) {
	n := n
	if n == nil {
		n = &Node{}
	}
	n.next = &Node{} // ERROR
}

type_switch :: proc(v: union {^Node, ^Big}) -> ^Node {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	copied := v
	copied = new(Node, a)
	#partial switch n in copied {
	case ^Node:
		return n // ERROR
	case ^Big:
		return n.n
	}
	return nil
}

Big :: struct {
	a, b, c, d, e, f, g, h, i, j, k, l, m: int,
	n: ^Node,
}

Node :: struct {
	next: ^Node,
	name: string,
}

make_node :: proc(name: string, allocator := context.allocator) -> ^Node {
	n := new(Node, allocator)
	n.name = name
	return n
}

wrong_name :: proc(n: ^Node) -> ^Node {
	return n
}

unknown :: proc(n: ^Node) {
}

// The element is stored in the same arena as pointers, but it isn't one.
integer_from_arena :: proc() -> Sized {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	inside := new(Sized, a)
	inside.link = new(int, a)
	sizes := make([]int, 1, a)
	return Sized{size = sizes[0]}
}

Sized :: struct {
	link: ^int,
	size: int,
}
