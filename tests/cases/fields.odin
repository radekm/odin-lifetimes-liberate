package fields

import "core:mem"
import "core:mem/virtual"

Pair :: struct {
	left:  ^int,
	right: ^int,
}

Nested :: struct {
	pair:  Pair,
	other: ^int,
}

Either :: struct #raw_union {
	a: ^int,
	b: ^int,
}

Packed :: struct #packed {
	flag: bool,
	kept: ^int,
	lost: ^int,
}

Derived :: struct {
	using base: Pair,
	own:        ^int,
}

State :: struct {
	arena: virtual.Arena,
	node:  ^int,
	kept:  ^int,
}

Generic :: struct($T: typeid) {
	first:  ^T,
	second: ^T,
}

last: ^int

direct :: proc() -> ^int {
	i: int
	pair: Pair
	pair.left = &i
	pair.right = last
	last = pair.right
	return pair.left // ERROR
}

literals :: proc() -> ^int {
	i: int
	named := Pair{left = &i, right = last}
	last = named.right
	last = named.left // ERROR
	positional := Pair{last, &i}
	last = positional.left
	return positional.right // ERROR
}

copies :: proc() -> ^int {
	i: int
	pair := Pair{left = &i}
	copied := pair
	pairs: [2]Pair
	pairs[0] = copied
	p := &pairs[1]
	last = p.right
	last = copied.right
	for each in pairs {
		last = each.right
		last = each.left // ERROR
	}
	return p.left // ERROR
}

nested :: proc() -> ^int {
	i: int
	n: Nested
	n.pair.left = &i
	last = n.other
	last = n.pair.right // ERROR
	return n.pair.left // ERROR
}

pointer_to_field :: proc() -> ^int {
	i: int
	pair: Pair
	p := &pair.left
	p^ = &i
	last = pair.right
	return pair.left // ERROR
}

raw_union :: proc() -> ^int {
	i: int
	either: Either
	either.a = &i
	literal := Either{a = &i}
	last = literal.b // ERROR
	return either.b // ERROR
}

packed :: proc() -> ^int {
	i: int
	x := Packed{lost = &i}
	last = x.kept
	return x.lost // ERROR
}

generic :: proc() -> ^int {
	i: int
	x: Generic(int)
	x.first = &i
	last = x.second
	return x.first // ERROR
}

Renamed :: struct {
	first:  ^int,
	second: ^int,
}

cast_pointer :: proc() -> ^int {
	i: int
	pair := Pair{left = &i}
	renamed := (^Renamed)(&pair)
	return renamed.first // ERROR
}

cast_through_rawptr :: proc() -> ^int {
	i: int
	pair: Pair
	data := rawptr(&pair)
	renamed := cast(^Renamed)data
	renamed.first = &i
	return pair.left // ERROR
}

transmuted :: proc() -> ^int {
	i: int
	pair := Pair{left = &i}
	renamed := transmute(Renamed)pair
	return renamed.first // ERROR
}

set_base :: proc(pair: ^Pair, value: ^int) {
	pair.left = value
}

get_base :: proc(pair: Pair) -> ^int {
	return pair.left
}

converted_by_using :: proc() -> ^int {
	i: int
	derived: Derived
	set_base(&derived, &i)
	return derived.base.left // ERROR
}

copied_by_using :: proc() -> ^int {
	i: int
	derived: Derived
	derived.base = Pair{left = &i}
	return get_base(derived) // ERROR
}

Outer :: struct {
	using derived: Derived,
	rest:          ^int,
}

nested_using :: proc() -> ^int {
	i: int
	outer: Outer
	set_base(&outer, &i)
	outer.right = last
	last = outer.rest
	return outer.left // ERROR
}

By_Pointer :: struct {
	using base: ^Pair,
	own:        ^int,
}

using_pointer :: proc() -> ^int {
	i: int
	pair: Pair
	x := By_Pointer{base = &pair}
	set_base(x, &i)
	last = x.own
	last = x.right
	return pair.left // ERROR
}

using_local_type :: proc() -> ^int {
	Local :: struct {
		using base: ^Pair,
		own:        ^int,
	}
	i: int
	pair: Pair
	x := Local{base = &pair}
	set_base(x, &i)
	return pair.left // ERROR
}

// Types of fields aren't exported for such structures.
Big :: struct {
	a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s, t: int,
	kept: ^int,
	lost: ^int,
}

big :: proc() -> ^int {
	i: int
	x: Big
	x.lost = &i
	last = x.kept
	return x.lost // ERROR
}

set_left :: proc(pair: ^Pair, value: ^int) {
	pair.left = value
}

get_right :: proc(pair: ^Pair) -> ^int {
	return pair.right
}

make_pair :: proc(left, right: ^int) -> Pair {
	return {left, right}
}

first_field :: proc(pair: ^Pair) -> ^^int {
	return &pair.left
}

calls :: proc() -> ^int {
	i: int
	pair: Pair
	set_left(&pair, &i)
	last = get_right(&pair)
	last = get_base(pair) // ERROR
	made := make_pair(last, &i)
	last = made.left
	last = made.right // ERROR
	other: Pair
	first_field(&other)^ = &i
	last = other.right
	return other.left // ERROR
}

swap_fields :: proc(pair: ^Pair) {
	pair.left, pair.right = pair.right, pair.left
}

swapped :: proc() -> ^int {
	i: int
	pair := Pair{left = &i}
	swap_fields(&pair)
	return pair.right // ERROR
}

read_as_renamed :: proc(data: rawptr) -> ^int {
	return (^Renamed)(data).first
}

cast_in_callee :: proc() -> ^int {
	i: int
	pair := Pair{left = &i}
	return read_as_renamed(&pair) // ERROR
}

// Only pointers to memory of the arena are released, not the whole state.
arena_in_struct :: proc() -> ^int {
	state: State
	defer virtual.arena_destroy(&state.arena)
	state.kept = last
	state.node = new(int, virtual.arena_allocator(&state.arena))
	last = state.kept
	return state.node // ERROR
}

destroy :: proc(state: ^State) {
	virtual.arena_destroy(&state.arena)
}

destroyed_by_callee :: proc(out: ^^int) {
	state: State
	p := &state.kept
	state.node = new(int, virtual.arena_allocator(&state.arena))
	defer p^ = nil
	defer last = state.node // ERROR
	out^ = state.kept
	out^ = state.node // ERROR
	destroy(&state)
}

Holder :: struct {
	allocator: mem.Allocator,
	backing:   mem.Allocator,
}

make_int :: proc(holder: Holder) -> ^int {
	return new(int, holder.backing)
}

make_other_int :: proc(holder: ^Holder) -> ^int {
	return new(int, holder.allocator)
}

allocators :: proc() -> ^int {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	holder := Holder{allocator = virtual.arena_allocator(&arena), backing = context.allocator}
	last = make_int(holder)
	return make_other_int(&holder) // ERROR
}

// The annotation says that `out^.right` gets `value`.
annotated :: proc(out: ^Pair, value: ^int) {
}

by_annotation :: proc() -> ^int {
	i: int
	pair: Pair
	annotated(&pair, &i)
	last = pair.left
	return pair.right // ERROR
}
