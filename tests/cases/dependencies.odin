package cases

import "core:mem/virtual"
import dep "dependency"

foreign import libc "system:c"

foreign libc {
	strlen :: proc "c" (s: cstring) -> uint ---
}

returns_node_from_dependency :: proc() -> ^dep.Node {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	node := dep.make_node_indirectly(a)
	_ = dep.count(node)
	return node // ERROR
}

registers_local_node :: proc() {
	node: dep.Node
	dep.register(&node) // ERROR
}

reads_field_of_dependency :: proc(node: ^dep.Node) -> ^dep.Node {
	local: dep.Node
	pair := dep.Pair{first = node, second = &local}
	return dep.first(&pair)
}

returns_local_from_pair :: proc(node: ^dep.Node) -> ^dep.Node {
	local: dep.Node
	pair := dep.Pair{first = &local, second = node}
	return dep.first(&pair) // ERROR
}

returns_last :: proc(node: ^dep.Node) -> ^dep.Node {
	nodes := []^dep.Node{node}
	return dep.last(nodes)
}

returns_local_last :: proc() -> ^dep.Node {
	local: dep.Node
	nodes := []^dep.Node{&local}
	return dep.last(nodes) // ERROR
}

frees_in_dependency :: proc() -> ^dep.Node {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	node := dep.make_node(nil, a)
	defer dep.release(a)
	return node // ERROR
}

// Errors inside of dependencies aren't visible anywhere else.
calls_wrong_dependency :: proc() {
	dep.keeps_local() // UNVERIFIED
	dep.keeps_local_indirectly() // UNVERIFIED
	dep.annotated()
}

calls_foreign :: proc() -> uint {
	text := [?]u8{'a', 0}
	return strlen(cstring(&text[0])) // UNVERIFIED
}
