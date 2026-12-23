package named_results

import "core:mem/virtual"
import "core:strings"

Code :: enum {
	None,
	Bad,
}

Failure :: union {
	Code,
	string,
}

NAME :: "x"

name :: proc(allocator := context.allocator) -> string {
	return strings.clone("x", allocator)
}

rename :: proc(s: string, allocator := context.allocator) -> (string, Code) {
	return strings.clone(s, allocator), .None
}

failure :: proc(allocator := context.allocator) -> Failure {
	return name(allocator)
}

replaced :: proc() -> (s: string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	s = name(a)
	s = strings.clone(s)
	return
}

replaced_after_block :: proc(b: bool) -> (s: string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	if b {
		s = name(a)
	}
	s = ""
	return
}

returned_when_empty :: proc() -> (s: string, ok: bool) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	s = name(a)
	if s == "" {
		ok = false
		return
	}
	return strings.clone(s), true
}

returned_without_pointers :: proc(n: int) -> (err: Failure) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	for _ in 0 ..< n {
		if err = failure(a); err == nil {
			return
		}
		if err == Code.Bad || err == Code.None {
			return
		}
	}
	return Code.Bad
}

last_result_of_or_return :: proc() -> (err: Failure) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	err = failure(a)
	failure() or_return
	return nil
}

not_replaced :: proc() -> (s: string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	s = name(a) // ERROR
	return
}

// When `rename` fails, the old value is returned.
or_return_before_replacement :: proc() -> (s: string, code: Code) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	s = name(a) // ERROR
	s = rename(s) or_return
	return
}

returned_when_not_empty :: proc() -> (s: string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	s = name(a) // ERROR
	if s != "" {
		return
	}
	return ""
}

returned_in_else :: proc() -> (s: string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	s = name(a) // ERROR
	if s == "" {
		s = "none"
	} else {
		return
	}
	return ""
}

returned_with_the_same_text :: proc(b: bool) -> (s: string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	s = name(a) // ERROR
	if s == "x" {
		return
	}
	s = name(a) // ERROR
	if s == NAME {
		return
	}
	return ""
}

returned_by_another_condition :: proc(b: bool) -> (s: string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	s = name(a) // ERROR
	if s == "" || b {
		return
	}
	return ""
}

condition_before_store :: proc() -> (s: string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	if s == "" {
		s = name(a) // ERROR
		return
	}
	return ""
}

next_iteration :: proc(n: int) -> (s: string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	for i in 0 ..< n {
		if i == 3 {
			return
		}
		s = name(a) // ERROR
	}
	return ""
}

left_loop :: proc(n: int) -> (s: string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	for i in 0 ..< n {
		s = name(a) // ERROR
		if i == 3 {
			break
		}
		s = ""
	}
	return
}

loop_never_runs :: proc(n: int) -> (s: string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	i := 0
	for s = name(a); i < n; s = "" { // ERROR
		i += 1
	}
	return
}

replaced_sometimes :: proc(n: int) -> (s: string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	s = name(a) // ERROR
	if n == 0 {
		s = ""
	}
	switch n {
	case 1:
		s = ""
	}
	return
}

replaced_by_itself :: proc() -> (s: string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	s = name(a)
	s = strings.trim_space(s) // ERROR
	return
}

replaced_another_field :: proc() -> (pair: struct {left, right: string}) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	pair.left = name(a) // ERROR
	pair.right = ""
	return
}
