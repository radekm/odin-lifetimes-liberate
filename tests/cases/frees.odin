package frees

import "core:fmt"
import "core:mem"
import "core:mem/virtual"

Item :: struct {
	value: ^int,
	size:  int,
}

State :: struct {
	allocator: mem.Allocator,
	item:      ^Item,
}

last: ^int

last_statement :: proc() {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	last = new(int, a) // ERROR
	n := new(int, a)
	fmt.println(n)
	free_all(a)
}

last_before_return :: proc() -> int {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n := new(int, a)
	size := n^
	free_all(a)
	return size
}

used_by_return :: proc() -> int {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n := new(int, a)
	free_all(a)
	return n^ // ERROR
}

used_field :: proc() -> int {
	arena: virtual.Arena
	item := Item{value = new(int, virtual.arena_allocator(&arena))}
	defer fmt.println(item.size)
	defer fmt.println(item.value) // ERROR
	virtual.arena_destroy(&arena)
	return item.value^ // ERROR
}

more_arenas :: proc() {
	first, second: virtual.Arena
	x := new(int, virtual.arena_allocator(&first))
	y := new(Item, virtual.arena_allocator(&second))
	y.value = x
	x^ = 1
	virtual.arena_destroy(&second)
	virtual.arena_destroy(&first)
}

not_last :: proc() {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n := new(int, a)
	free_all(a) // UNVERIFIED
	n = new(int, a)
	fmt.println(n)
	free_all(a)
}

deferred_after_last :: proc() {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n := new(int, a)
	defer fmt.println(n) // ERROR
	free_all(a)
}

loop :: proc(xs: []int) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	longest: ^int
	for x in xs {
		n := new(int, a)
		n^ = x
		longest = n // ERROR
		free_all(a)
	}
	fmt.println(longest)
}

// Nothing leaves the loop body before the arena is freed.
loop_contents :: proc(xs: []int) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	for x in xs {
		x := x
		if x == 0 {
			continue
		}
		item := new(Item, a)
		item.value = &x
		free_all(a)
	}
}

loop_contents_kept :: proc(xs: []int) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	for x in xs {
		x := x
		item := new(Item, a)
		item.value = &x // ERROR
		if x == 0 {
			continue
		}
		free_all(a)
	}
}

inner_loop_contents_kept :: proc(xs: []int) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	for x in xs {
		x := x
		item := new(Item, a)
		for i in 0 ..< x {
			if i == 5 {
				return
			}
			item.value = &x // ERROR
		}
		free_all(a)
	}
}

early_return :: proc(cond: bool) -> int {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n := new(int, a)
	defer fmt.println("done")
	if cond {
		free_all(a)
		return 0
	}
	n^ = 1
	size := n^
	free_all(a)
	return size
}

early_return_defer :: proc(cond: bool) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n := new(int, a)
	defer fmt.println(n) // ERROR
	if cond {
		free_all(a)
		return
	}
}

branch :: proc(cond: bool) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n := new(int, a) // ERROR
	if cond {
		free_all(a)
	}
	fmt.println(n)
}

when_block :: proc() {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n := new(int, a)
	when ODIN_OS != .Unknown {
		free_all(a) // UNVERIFIED
	}
	fmt.println(n)
}

// `p` is the arena, but it could also be another arena allocated from it.
handle :: proc(xs: []int) {
	arena: virtual.Arena
	p := &arena // UNVERIFIED
	for x in xs {
		n := new(int, virtual.arena_allocator(p))
		n^ = x
		virtual.arena_free_all(p)
	}
}

destroy :: proc(state: ^State) {
	free_all(state.allocator)
}

// The annotation says that it frees the allocator.
release :: proc(state: ^State) {
}

by_annotation :: proc() {
	arena: virtual.Arena
	state := State{allocator = virtual.arena_allocator(&arena)}
	last = new(int, state.allocator) // ERROR
	release(&state)
}

destroy_deferred :: proc(state: ^State) {
	defer destroy(state)
	state.item = nil
}

by_callee :: proc() -> ^int {
	arena: virtual.Arena
	state := State{allocator = virtual.arena_allocator(&arena)}
	defer destroy_deferred(&state)
	return new(int, state.allocator) // ERROR
}

by_callee_last :: proc() {
	arena: virtual.Arena
	state := State{allocator = virtual.arena_allocator(&arena)}
	last = new(int, state.allocator) // ERROR
	destroy(&state)
}

by_callee_in_the_middle :: proc() {
	arena: virtual.Arena
	state := State{allocator = virtual.arena_allocator(&arena)}
	n := new(int, state.allocator)
	destroy(&state) // UNVERIFIED
	fmt.println(n)
}

// Only the caller knows whether `item` belongs to the arena.
free_and_use :: proc(allocator: mem.Allocator, item: ^Item) -> int {
	free_all(allocator)
	return item.size
}

free_in_the_middle :: proc(allocator: mem.Allocator, item: ^Item) {
	free_all(allocator)
	item.size = 1
}

free_in_loop :: proc(allocator: mem.Allocator) {
	for i in 0 ..< 3 {
		n := new(int, allocator)
		n^ = i
		free_all(allocator)
	}
}

after_free_in_callee :: proc(item: ^Item) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	inside := new(Item, a)
	free_and_use(a, inside) // UNVERIFIED
}

middle_in_callee :: proc(item: ^Item) {
	arena: virtual.Arena
	free_in_the_middle(virtual.arena_allocator(&arena), item) // UNVERIFIED
}

loop_in_callee :: proc() {
	arena: virtual.Arena
	free_in_loop(virtual.arena_allocator(&arena)) // UNVERIFIED
}

outside_item :: proc(item: ^Item) {
	arena: virtual.Arena
	free_and_use(virtual.arena_allocator(&arena), item)
}

returned_from_callee :: proc(allocator: mem.Allocator) -> ^int {
	defer free_all(allocator)
	return new(int, allocator) // ERROR
}

store_and_free :: proc(allocator: mem.Allocator, item: ^Item) {
	item.value = new(int, allocator)
	free_all(allocator)
}

store_to_released :: proc() {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	item := new(Item, a)
	store_and_free(a, item)
}

store_to_outside :: proc(item: ^Item) {
	arena: virtual.Arena
	store_and_free(virtual.arena_allocator(&arena), item) // ERROR
}

default_allocator :: proc(allocator := context.allocator) {
	free_all(allocator)
}

calls_default :: proc() {
	default_allocator()
}

used_after_reset :: proc() -> int {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	n := new(int, mem.dynamic_arena_allocator(&arena))
	defer mem.dynamic_arena_destroy(&arena)
	mem.dynamic_arena_reset(&arena)
	return n^ // ERROR
}

reset_in_the_middle :: proc() {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	n := new(int, mem.dynamic_arena_allocator(&arena))
	mem.dynamic_arena_reset(&arena) // UNVERIFIED
	fmt.println(n)
}
