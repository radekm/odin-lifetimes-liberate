package restored_fields

import "base:runtime"
import "core:mem/virtual"

Info :: struct {
	arg:   ^int,
	other: ^int,
	next:  ^Info,
	pair:  struct {a, b: ^int},
	xs:    []^int,
}

State :: struct {
	arena: virtual.Arena,
	other: ^int,
}

last: ^int

use :: proc(p: ^int) -> int {
	return p^ if p != nil else 0
}

read_arg :: proc(fi: ^Info) -> int {
	return use(fi.arg)
}

leak_arg :: proc(fi: ^Info) {
	last = fi.arg
}

move_arg :: proc(fi: ^Info) {
	fi.other = fi.arg
}

fails :: proc() -> bool {
	return last == nil
}

restored_by_defer :: proc(fi: ^Info) -> int {
	x: int
	prev := fi.arg
	defer fi.arg = prev
	fi.arg = &x
	return read_arg(fi)
}

restored_by_assignment :: proc(fi: ^Info) {
	x: int
	prev := fi.arg
	fi.arg = &x
	read_arg(fi)
	fi.arg = prev
}

with_arg :: proc(fi: ^Info, data: ^int) {
	prev := fi.arg
	defer fi.arg = prev
	fi.arg = data
	read_arg(fi)
}

restored_by_callee :: proc(fi: ^Info) {
	x: int
	with_arg(fi, &x)
	read_arg(fi)
}

restored_in_loop :: proc(fi: ^Info, n: int) {
	for i in 0 ..< n {
		x := i
		prev := fi.arg
		fi.arg = &x
		read_arg(fi)
		fi.arg = prev
	}
}

unknown_before :: proc(callback: proc(fi: ^Info), fi: ^Info) {
	x: int
	callback(fi)
	prev := fi.arg
	defer fi.arg = prev
	fi.arg = &x
}

recursive :: proc(fi: ^Info, n: int) {
	x: int
	prev := fi.arg
	defer fi.arg = prev
	fi.arg = &x
	if n > 0 {
		recursive(fi, n - 1)
	}
}

arena_restored :: proc(fi: ^Info) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	prev := fi.arg
	defer fi.arg = prev
	fi.arg = new(int, a)
}

set :: proc(fi: ^Info, data: ^int) -> bool {
	fi.arg = data
	return data != nil
}

set_and_fail :: proc(fi: ^Info, data: ^int) -> (n: int, ok: bool) {
	fi.arg = data
	return 1, false
}

store_by_call :: proc(fi: ^Info) {
	x: int
	prev := fi.arg
	set(fi, &x)
	fi.arg = prev
}

in_condition :: proc(fi: ^Info) {
	x: int
	prev := fi.arg
	if set(fi, &x) {
		_ = fi.arg^
	}
	fi.arg = prev
}

whole_field :: proc(fi: ^Info) {
	x: int
	prev := fi.pair
	defer fi.pair = prev
	fi.pair.b = &x
}

nested_restores :: proc(fi: ^Info) {
	x, y: int
	prev := fi.arg
	defer fi.arg = prev
	fi.arg = &x
	{
		inner := fi.arg
		fi.arg = &y
		fi.arg = inner
	}
}

under_guard :: proc(fi: ^Info) {
	prev := fi.arg
	defer fi.arg = prev
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	fi.arg = new(int, context.temp_allocator)
}

freed_by_callee :: proc(fi: ^Info, arena: ^virtual.Arena) {
	prev := fi.arg
	defer fi.arg = prev
	defer virtual.arena_destroy(arena)
	fi.arg = new(int, virtual.arena_allocator(arena))
}

early_return :: proc(fi: ^Info, b: bool) {
	x: int
	prev := fi.arg
	fi.arg = &x // ERROR
	if b {
		return
	}
	fi.arg = prev
}

after_or_return :: proc(fi: ^Info) -> bool {
	x: int
	prev := fi.arg
	fi.arg = &x // ERROR
	fails() or_return
	fi.arg = prev
	return true
}

left_by_break :: proc(fi: ^Info, n: int) {
	for i in 0 ..< n {
		x := i
		prev := fi.arg
		fi.arg = &x // ERROR
		if i == 3 {
			break
		}
		fi.arg = prev
	}
}

defer_sometimes :: proc(fi: ^Info, b: bool) {
	x: int
	prev := fi.arg
	defer if b {
		fi.arg = prev
	}
	fi.arg = &x // ERROR
}

defer_registered_late :: proc(fi: ^Info, b: bool) {
	x: int
	prev := fi.arg
	fi.arg = &x // ERROR
	if b {
		return
	}
	defer fi.arg = prev
}

restored_too_late :: proc(fi: ^Info) {
	prev := fi.arg
	{
		x: int
		fi.arg = &x // ERROR
	}
	read_arg(fi)
	fi.arg = prev
}

restored_by_outer_defer :: proc(fi: ^Info) {
	prev := fi.arg
	defer fi.arg = prev
	{
		x: int
		fi.arg = &x // ERROR
	}
	read_arg(fi)
}

other_field_restored :: proc(fi: ^Info) {
	x: int
	prev := fi.other
	defer fi.other = prev
	fi.arg = &x // ERROR
}

saved_too_late :: proc(fi: ^Info) {
	x: int
	fi.arg = &x // ERROR
	prev := fi.arg
	defer fi.arg = prev
}

leaked_meanwhile :: proc(fi: ^Info) {
	x: int
	prev := fi.arg
	defer fi.arg = prev
	fi.arg = &x
	leak_arg(fi) // ERROR
}

moved_meanwhile :: proc(fi: ^Info) {
	x: int
	prev := fi.arg
	defer fi.arg = prev
	fi.arg = &x
	move_arg(fi) // ERROR
}

returned_after_restore :: proc(fi: ^Info) -> ^int {
	x: int
	prev := fi.arg
	defer fi.arg = prev
	fi.arg = &x
	return fi.arg // ERROR
}

leaked_by_alias :: proc(fi, same: ^Info, data: ^int) {
	prev := fi.arg
	defer fi.arg = prev
	fi.arg = data
	last = same.arg
}

calls_alias :: proc() {
	x: int
	info: Info
	leaked_by_alias(&info, &info, &x) // ERROR
}

recursive_leak :: proc(fi: ^Info, n: int) {
	x: int
	last = fi.arg
	prev := fi.arg
	defer fi.arg = prev
	fi.arg = &x
	if n > 0 {
		recursive_leak(fi, n - 1) // ERROR
	}
}

inner_pointer :: proc(fi: ^Info) {
	x: int
	prev := fi.next.arg
	fi.next.arg = &x // ERROR
	fi.next = nil
	fi.next.arg = prev
}

another_pointer :: proc(a, b: ^Info, c: bool) {
	x: int
	p := a
	prev := p.arg
	p.arg = &x // ERROR
	if c {
		p = b
	}
	p.arg = prev
}

arena_read_between :: proc(fi: ^Info) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	prev := fi.arg
	defer fi.arg = prev
	defer read_arg(fi)
	defer use(fi.arg) // ERROR
	defer free_all(a)
	fi.arg = new(int, a)
}

arena_in_loop :: proc(fi: ^Info, n: int) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	prev := fi.arg
	defer fi.arg = prev
	for _ in 0 ..< n {
		defer free_all(a)
		fi.arg = new(int, a) // ERROR
	}
}

// `item` belongs to the arena, so the last statement doesn't change it.
arena_of_caller :: proc(state: ^State, out: ^^Info) {
	x: int
	item := new(Info, virtual.arena_allocator(&state.arena))
	out^ = item
	item.arg = &x // ERROR
	state.arena = {}
}

call_back :: proc(callback: proc(fi: ^Info), fi: ^Info) {
	callback(fi)
}

unknown_meanwhile :: proc(callback: proc(fi: ^Info), fi: ^Info) {
	x: int
	prev := fi.arg
	defer fi.arg = prev
	fi.arg = &x
	callback(fi) // UNVERIFIED
}

unknown_indirectly :: proc(fi: ^Info) {
	x: int
	prev := fi.arg
	defer fi.arg = prev
	fi.arg = &x
	call_back(leak_arg, fi) // UNVERIFIED
}

store_by_call_or_return :: proc(fi: ^Info) -> (n: int, ok: bool) {
	x: int
	prev := fi.arg
	n = set_and_fail(fi, &x) or_return // ERROR
	fi.arg = prev
	return n, true
}

second_on_the_left :: proc(fi: ^Info) {
	x: int
	n: int
	prev := fi.arg
	n, fi.arg = 1, &x
	last = fi.arg // ERROR
	fi.arg = prev
}

labeled :: proc(fi: ^Info, n: int) {
	outer: for i in 0 ..< n {
		x := i
		prev := fi.arg
		for j in 0 ..< n {
			fi.arg = &x // ERROR
			if j == 2 {
				break outer
			}
		}
		fi.arg = prev
	}
}

in_switch :: proc(fi: ^Info, n: int) {
	x: int
	prev := fi.arg
	switch n {
	case 1:
		fi.arg = &x // ERROR
	case 2:
		fi.arg = prev
	}
}

// The other case is not distinguished.
switch_restored :: proc(fi: ^Info, n: int) {
	x: int
	prev := fi.arg
	switch n {
	case 1:
		fi.arg = &x // ERROR
	case 2:
		return
	}
	fi.arg = prev
}

read_in_earlier_iteration :: proc(fi: ^Info, n: int) {
	x: int
	prev := fi.arg
	for i in 0 ..< n {
		last = fi.arg // ERROR
		fi.arg = &x
	}
	fi.arg = prev
}

part_of_field :: proc(fi: ^Info) {
	x: int
	prev := fi.pair.a
	defer fi.pair.a = prev
	fi.pair.b = &x // ERROR
}

elements :: proc(fi: ^Info) {
	x: int
	prev := fi.xs
	defer fi.xs = prev
	fi.xs[0] = &x // ERROR
}

store_in_defer :: proc(fi: ^Info) {
	x: int
	prev := fi.arg
	defer fi.arg = &x // ERROR
	defer fi.arg = prev
}

saved_elsewhere :: proc(fi: ^Info) {
	x: int
	prev := fi.arg
	fi.arg = &x
	kept := fi.arg
	fi.arg = prev
	last = kept // ERROR
}

loop_never_runs :: proc(fi: ^Info, n: int) {
	x: int
	prev := fi.arg
	i := 0
	for fi.arg = &x; i < n; fi.arg = prev { // ERROR
		i += 1
	}
}
