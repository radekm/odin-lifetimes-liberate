package cases

import "core:mem"
import "core:mem/virtual"

Item :: struct {
	value: ^int,
	inner: struct {
		values: [2]^int,
	},
}

double_pointer :: proc() -> ^int {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	p: ^int
	pp := &p
	pp^ = new(int, a)
	return p // ERROR
}

nested_fields :: proc() -> (item: Item) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	item.inner.values[1] = new(int, a) // ERROR
	return
}

copied_fields :: proc() -> (item: Item) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	local: Item
	local.inner.values[1] = new(int, a)
	item = local // ERROR
	return
}

// `b` is changed through a pointer.
changed_allocator :: proc() {
	outer_arena, inner_arena: virtual.Arena
	b := virtual.arena_allocator(&outer_arena)
	x: ^int
	{
		defer virtual.arena_destroy(&inner_arena)
		pb := &b
		pb^ = virtual.arena_allocator(&inner_arena)
		x = new(int, b) // ERROR
	}
	_ = x
}

allocator_in_struct :: proc() -> ^int {
	State :: struct {
		allocator: mem.Allocator,
	}
	arena: virtual.Arena
	state := State{virtual.arena_allocator(&arena)}
	defer free_all(state.allocator)
	return new(int, state.allocator) // ERROR
}

later_iteration :: proc(n: int) -> ^int {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	first, second, third: ^int
	for i in 0 ..< n {
		third = second
		second = first
		first = new(int, virtual.arena_allocator(&arena))
	}
	return third // ERROR
}

either :: proc(cond: bool) -> ^int {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	allocator := context.allocator
	if cond {
		allocator = virtual.arena_allocator(&arena)
	}
	x := new(int, allocator)
	y := new(int)
	if cond {
		return x // ERROR
	}
	return y
}

slices :: proc(xs: []^int) -> []^int {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	copied := make([]^int, len(xs), a)
	copy(copied, xs)
	xs[0] = copied[0]
	xs[1] = new(int, a) // ERROR
	part := copied[1:]
	if len(part) > 1 {
		return part // ERROR
	}
	return xs
}
