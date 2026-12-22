# Annotations

An annotation says how pointers flow through a procedure. Annotations for `base` and `core` are in
[annotations/core.txt](../../annotations/core.txt) and are built into the program. More files can be added with
`-annotations:<file>`, later ones override earlier ones.

Procedures of the checked package don't need annotations, they are inferred from bodies. A written annotation has
precedence, so it can help where the body isn't understood.

There is one procedure per line, `#` starts a comment:

```
core:strings.clone        return <- allocator
core:strings.split        return <- allocator, return^ <- s
base:runtime.append_elem  array^^ <- arg
base:runtime.mem_free_all free allocator
core:fmt.println
app.make_node             return <- allocator, return^ <- name
app.register              {outside}^ <- node
```

- The name is `collection:path.procedure` for `base`, `core` and `vendor`, and `package.procedure` for everything else.
  Members of a procedure group are annotated separately.
- `dst <- src` says that `dst` may contain pointers from `src`. Both are names of parameters or results. `{outside}`
  is memory which isn't reached by parameters: globals and `context`. `context.allocator` can be used as a source too.
- Each result is separate. `return.0` is the first one, `return.1` the second one and so on, `return` is short for
  `return.0`. Commas separate flows, not results.
- Each `^` is one dereference. `array^^` are elements of a dynamic array passed by a pointer, `s^` are elements of a
  slice. A parameter used as a destination needs at least one `^`.
- `dst <- {}` says that `dst` contains no pointers. A result which may contain pointers has to be mentioned, otherwise
  the call is unverified.
- `free param` says that the procedure frees the arena behind the parameter. It can be dereferenced too: `free state^`.
- A name alone says that no pointers are kept. It's enough only when the results can't contain pointers.

A call without an annotation is unverified only when it gets a pointer to local memory.
