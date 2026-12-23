// Imported by `dependencies.odin`.
package dependency

import "core:mem"
import "nested"

Node :: struct {
	next: ^Node,
	text: string,
}

// `nested` has a different type of the same name.
Pair :: struct {
	first:  ^Node,
	second: ^Node,
}

global: ^Node

make_node :: proc(next: ^Node, allocator: mem.Allocator) -> ^Node {
	node := new(Node, allocator)
	node.next = next
	return node
}

make_node_indirectly :: proc(allocator: mem.Allocator) -> ^Node {
	return make_node(nil, allocator)
}

first :: proc(pair: ^Pair) -> ^Node {
	return pair.first
}

last :: proc(nodes: []$T) -> T {
	return nodes[len(nodes) - 1]
}

register :: proc(node: ^Node) {
	global = node
}

release :: proc(allocator: mem.Allocator) {
	free_all(allocator)
}

count :: proc(node: ^Node) -> (n: int) {
	for it := node; it != nil; it = it.next {
		n += nested.number_of(1)
	}
	return
}

keeps_local :: proc() {
	node: Node
	global = &node
}

keeps_local_indirectly :: proc() {
	keeps_local()
}

annotated :: proc() {
	keeps_local()
}

// Types of the same names are in `names.odin`.
Reader :: struct {
	node: ^Node,
}

Wrapper :: struct {
	node: ^Node,
}

Choice :: struct #raw_union {
	left:  ^Node,
	right: ^Node,
}

get_node :: proc(reader: ^Reader) -> ^Node {
	return reader.node
}

get_wrapped :: proc(wrapper: ^Wrapper) -> ^Node {
	return wrapper.node
}

set_wrapped :: proc(wrapper: ^Wrapper, node: ^Node) {
	wrapper.node = node
}
