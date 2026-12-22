# Annotations

An annotation says how pointers flow through a procedure. Annotations for `base` and `core` are in
[annotations/core.txt](../../annotations/core.txt) and are built into the program. More files can be added with
`-annotations:<file>`, later ones override earlier ones.

Procedures with a body don't need annotations, they are inferred, even in other packages. A written annotation has
precedence, so it can help where the body isn't understood.

There is one procedure per line, `#` starts a comment:

```
core:strings.clone        return <- allocator
core:strings.split        return <- allocator, return^ <- s
base:runtime.append_elem  array^^ <- arg, grow array^
base:runtime.mem_free_all free allocator
core:fmt.println
app.make_node             return <- allocator, return^ <- name
app.register              {outside}^ <- node
```

- The name is `collection:path.procedure` for `base`, `core` and `vendor`, and `package.procedure` for everything else.
  Members of a procedure group are annotated separately.
- `dst <- src` says that `dst` may contain pointers from `src`. Both are names of parameters or results. `{outside}`
  is memory which isn't reached by parameters: globals.
- `context` is a parameter too: `return <- context.temp_allocator`, `free context.allocator`. It can't be a destination,
  because changes made by the called procedure aren't visible to the caller.
- Each result is separate. `return.0` is the first one, `return.1` the second one and so on, `return` is short for
  `return.0`. Commas separate flows, not results.
- Each `^` is one dereference. `array^^` are elements of a dynamic array passed by a pointer, `s^` are elements of a
  slice. A parameter used as a destination needs at least one `^`.
- `.field` is a field of a structure: `return <- state^.allocator`, `pair^.left <- value`. Only the outermost field of
  each structure is used, and without it all fields are meant.
- `&` at the beginning means a pointer to the field instead of what is stored in it, see [below](#pointers-to-fields).
- `dst <- {}` says that `dst` contains no pointers. A result which may contain pointers has to be mentioned, otherwise
  the call is unverified.
- `free param` says that the procedure frees the arena behind the parameter. It can be dereferenced too:
  `free state^.allocator`.
- `grow path` says that the dynamic array or map at `path` allocates from `context.allocator` when it has no allocator
  yet: `grow array^`, `grow b^.buf`.
- `guard path` says that memory allocated from the allocator after the call is freed at the end of the caller's block.
  The path is either `context.temp_allocator` or `return` when the allocator is the result.
- A name alone says that no pointers are kept. It's enough only when the results can't contain pointers.

A call without an annotation is unverified only when it gets a pointer to local memory. `context` counts too, unless the
calling convention doesn't pass it, as in `proc "contextless"` and `proc "c"`.

## Pointers to fields

`&` has the same meaning as in Odin. But `^` is always written, so `state.arena` in Odin is `state^.arena` here.

```odin
State :: struct {
	arena:     virtual.Arena, // the arena is a part of the structure
	allocator: mem.Allocator, // points to an arena which is somewhere else
}

get_allocator :: proc(state: ^State) -> mem.Allocator {
	return state.allocator
}

get_arena :: proc(state: ^State) -> ^virtual.Arena {
	return &state.arena
}

free_allocator :: proc(state: ^State) {
	free_all(state.allocator)
}

destroy_arena :: proc(state: ^State) {
	virtual.arena_destroy(&state.arena)
}
```

```
app.get_allocator         return <- state^.allocator
app.get_arena             return <- &state^.arena
app.free_allocator        free state^.allocator
app.destroy_arena         free &state^.arena
```

- `state^.allocator` is what is stored in the field, so the result of `get_allocator` points to the arena behind the
  allocator.
- `&state^.arena` is the address of the field, so the result of `get_arena` points into `state`. Without `&` the result
  would point only where pointers stored in the arena do, and returning `get_arena(&state)` for a local `state` wouldn't
  be reported.
