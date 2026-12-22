// Imported only by `dependency`.
package nested

// Has the same name as a different type in `dependency`.
Pair :: struct {
	number: int,
}

number_of :: proc(number: int) -> int {
	pair := Pair{number}
	return pair.number
}
