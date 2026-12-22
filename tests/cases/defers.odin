package cases

import "core:fmt"
import "core:mem/virtual"

print_after_free :: proc() {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n: ^int
	defer fmt.println(n) // ERROR
	defer free_all(a)
	defer fmt.println(n)
	n = new(int, a)
}

destroy_after_free :: proc() {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer virtual.arena_destroy(&arena)
	defer free_all(a)
	n := new(int, a)
	n^ = 1
}

freed_in_defer_block :: proc() -> ^int {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n := new(int, a)
	defer {
		fmt.println(n)
		free_all(a)
	}
	return n // ERROR
}

used_after_free_in_defer_block :: proc() {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n := new(int, a)
	defer {
		free_all(a) // UNVERIFIED
		fmt.println(n)
	}
}

freed_in_the_middle :: proc() {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n := new(int, a)
	free_all(a) // UNVERIFIED
	fmt.println(n)
}

conditional :: proc(cond: bool) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	n := new(int, a)
	defer if cond {
		free_all(a) // UNVERIFIED
	}
	fmt.println(n)
}

caller_memory :: proc(allocator := context.allocator) {
	defer free_all(allocator) // UNVERIFIED
	defer free_all(context.temp_allocator) // UNVERIFIED
}

Item :: struct {
	value: ^int,
}

// The arena doesn't keep `&x` after the end of the loop body, because it's released there.
arena_contents :: proc(xs: []int) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	for x in xs {
		defer free_all(a)
		x := x
		item := new(Item, a)
		item.value = &x
	}
}

// The body may be left before `defer`.
arena_contents_kept :: proc(xs: []int) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	for x in xs {
		x := x
		item := new(Item, a)
		item.value = &x // ERROR
		if x == 0 {
			break
		}
		defer free_all(a)
	}
}
