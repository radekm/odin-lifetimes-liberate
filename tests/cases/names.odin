package cases

import dep "dependency"

// All these types have the same names as those in `dependency`.
Reader :: struct {
	inner: dep.Reader,
	other: ^dep.Node,
}

Wrapper :: struct {
	using inner: dep.Wrapper,
	other:       ^dep.Node,
}

Choice :: struct {
	inner: dep.Choice,
	other: ^dep.Node,
}

set_other :: proc(reader: ^Reader, node: ^dep.Node) {
	reader.other = node
}

returns_different_field :: proc(node: ^dep.Node) -> ^dep.Node {
	local: dep.Node
	reader: Reader
	reader.inner.node = node
	set_other(&reader, &local)
	return dep.get_node(&reader.inner)
}

returns_same_field :: proc(node: ^dep.Node) -> ^dep.Node {
	local: dep.Node
	reader: Reader
	reader.inner.node = node
	set_other(&reader, &local)
	return reader.other // ERROR
}

returns_all_fields :: proc() -> Reader {
	local: dep.Node
	reader: Reader
	set_other(&reader, &local)
	return reader // ERROR
}

returns_nested_field :: proc() -> ^dep.Node {
	local: dep.Node
	reader: Reader
	reader.inner.node = &local
	return dep.get_node(&reader.inner) // ERROR
}

returns_field_of_literal :: proc() -> ^dep.Node {
	local: dep.Node
	reader := Reader{other = &local}
	return reader.other // ERROR
}

writes_by_using :: proc() -> dep.Wrapper {
	local: dep.Node
	wrapper: Wrapper
	wrapper.node = &local
	return wrapper.inner // ERROR
}

reads_by_using :: proc() -> ^dep.Node {
	local: dep.Node
	wrapper: Wrapper
	wrapper.inner = dep.Wrapper{&local}
	return wrapper.node // ERROR
}

passes_by_using :: proc() -> ^dep.Node {
	local: dep.Node
	wrapper: Wrapper
	dep.set_wrapped(&wrapper, &local)
	return wrapper.inner.node // ERROR
}

reads_passed_by_using :: proc() -> ^dep.Node {
	local: dep.Node
	wrapper: Wrapper
	wrapper.inner.node = &local
	return dep.get_wrapped(&wrapper) // ERROR
}

returns_overlapping_field :: proc() -> ^dep.Node {
	local: dep.Node
	choice: dep.Choice
	choice.left = &local
	return choice.right // ERROR
}

keeps_different_choice :: proc(choice: ^Choice) {
	choice.other = nil
}
