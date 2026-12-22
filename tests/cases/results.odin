package results

import "core:mem/virtual"

unnamed :: proc(text: string, allocator := context.allocator) -> (^int, string) {
	return new(int, allocator), text
}

forgotten :: proc(allocator := context.allocator) -> (node: ^int, rest: string, ok: bool) {
	return new(int, allocator), "", true
}

empty :: proc(text: string, allocator := context.allocator) -> (node: ^int, nothing: string, free: string) {
	return new(int, allocator), "", text
}

too_many :: proc(text: string, allocator := context.allocator) -> (^int, int) {
	return new(int, allocator), 0
}

separate_results :: proc(text: string) -> (^int, string) {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	node, rest := unnamed(text, a)
	if rest == "" {
		return node, "" // ERROR
	}
	return nil, rest
}

second_result :: proc() -> string {
	buffer: [4]byte
	_, rest := unnamed(string(buffer[:]))
	return rest // ERROR
}

missing_result :: proc() {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	_, _, _ = forgotten(virtual.arena_allocator(&arena)) // UNVERIFIED
	_, _, _ = forgotten()
}

unusual_names :: proc() -> (string, string) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	buffer: [4]byte
	_, x, y := empty(string(buffer[:]), virtual.arena_allocator(&arena))
	if x == "" {
		return x, ""
	}
	return x, y // ERROR
}

wrong_index :: proc() {
	_, _ = too_many("") // UNVERIFIED
}
