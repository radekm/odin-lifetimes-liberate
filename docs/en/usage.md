# Usage

Liberate finds pointers to memory of an arena which may be used after the arena is freed. It follows pointers through
called procedures and needs no changes of the checked code. The method is based on the paper
[When Lifetimes Liberate](../when-lifetimes-liberate.pdf).

```
./build.sh          # builds build/liberate
./build.sh test     # runs the tests
build/liberate <package directory or .odin file> [-annotations:<file>]... [odin check flags]
```

It runs `odin` from `PATH`, which must support `-export-semantics` (dev-2026-12).

```odin
run :: proc() -> ^Node {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	n := new(Node, a)
	return n // Error: the returned value may point to `arena`, which is freed on line 4
}
```

There are two kinds of messages:

- `Error`: a pointer may outlive the memory it points to.
- `Unverified`: the code isn't understood, or a called procedure has neither a body nor an
  [annotation](annotations.md). The uncertain value is then assumed to be harmless, so errors which follow from it are
  not reported. When the uncertain value came from a parameter, it's reported in callers which pass local memory.

Exit codes are 0 (nothing found), 1 (errors), 2 (only unverified code) and 3 (the check could not run).

## How it works

- Each variable has a set of variables whose memory can be reached through it. Memory allocated from an arena belongs to
  the variable of the arena.
- An allocator is an ordinary value, so `new(T, a)` reaches whatever `a` reaches.
- Fields of a structure are distinguished, but only the outermost ones: `a.b.c` and `a.b.d` are the same. Fields which
  may overlap are not distinguished, for example in `#raw_union` or after a pointer is cast to a different structure.
- The sets only grow, and the procedure is walked until they stop growing. The order of statements doesn't matter and
  no control flow graph is needed.
- An arena is freed at the end of the block with `defer free_all(a)`, or with `free_all(a)` as the last statement. Only
  `return` and other calls which free arenas may follow. Local variables end with their block too.
- When `return` follows in a nested block, the arena is freed at the end of the procedure.
- A pointer stored to a named result is considered returned, unless the result is set again before it can be returned:
  by a later `x = ...` or `return` with values which isn't in a more nested block. A `return` without values, `or_return`
  or `break` between them can return the old value, except in the body of `if x == nil`, `if x == ""` and similar
  conditions which mean that there's no pointer in it.
- Variables with `@(static)` and `@(thread_local)` outlive all arenas of the procedure.
- An [annotation](annotations.md) is inferred for each procedure of the checked package and for procedures it calls in
  other packages: where its parameters flow and which of them it frees. Its callers use it like a written one.
  Recursive procedures are repeated until nothing changes.
- Only problems in the checked package are printed. When there's an error or unverified code inside of a dependency,
  calls which lead to it are unverified and the message says where the first problem is. A written annotation of the
  called procedure silences it.
- `context` is a hidden parameter. Its change lasts until the end of the block, so what it contains depends only on the
  place in the code. `free_all(context.allocator)` and `free_all(context.temp_allocator)` are handled like freeing any
  other parameter. `main` has no caller, so problems with arenas which it frees are reported there.
- A dynamic array or map without an allocator takes the one from `context` where it grows. When it may already have
  another one and the one from `context` wouldn't live long enough, the allocation is unverified.
- After `runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()`, new memory from `context.temp_allocator` is freed at the end of the
  block. Older temporary memory isn't affected, neither is that of callers. When another allocator used under the guard
  can be the same arena and isn't excluded by `ignore = allocator == context.temp_allocator`, the call which passes both
  is unverified.
- A pointer can't be stored where it would outlive its target, unless it's always replaced before the target is released.
  It works for a whole field `p.f` of a structure passed as the parameter `p`:

  ```odin
  prev := p.f
  defer p.f = prev // or `p.f = prev` later, with no `return`, `or_return`, `break` or `continue` in between
  p.f = &local
  ```

  Meanwhile the pointer is visible to all code, including called procedures, so an error is reported where it could be
  copied somewhere else. Calls which could pass it to code which isn't understood are unverified.

## Limitations

- Arenas can be freed only at the end of a block or `defer`. Freeing in the middle of a block is unverified. The end of
  a `when` block counts as the middle, and so does freeing followed by `break` or `continue`.
- Freeing a global arena is unverified, and so is freeing an allocator from `runtime.default_context()` or a guarded one.
- An allocator hidden in a structure which is passed under a guard to another procedure isn't compared with the guarded
  one.
- Procedures with `@(deferred_*)` attributes are unverified, except for guards described by [annotations](annotations.md).
- Memory returned by an unverified procedure has an unknown lifetime. Storing pointers there is unverified.
- Procedures without a body, such as those from C, need annotations.
- Procedures from other packages which have more than 100 flows are considered too complex and calls of them are
  unverified. It happens mostly in packages with big recursive procedures such as `core:odin/parser`.
- Types are exported without names of packages. When a package uses two different types of the same name, neither is
  understood. Their fields are distinguished only when they are accessed as `a.b` and no type of that name contains
  `using`.
- Dependencies in directories behind symbolic links aren't inferred and need annotations.
- The first two dereferences of a parameter are distinguished, all deeper ones are considered the same, including
  fields.
- All values of one arena are considered the same variable, so the same field of different values isn't distinguished.
- `free` and `delete` of single allocations are ignored, and so is memory which a growing array or map leaves behind.
- Annotations are trusted, they are not checked against bodies of procedures.
- A slice made for variadic arguments is assumed not to be kept by the called procedure.
- Memory of a local arena which is never freed is considered lost at the end of the arena's block.
- Storing one parameter to memory of another isn't reported in the callee, but in callers for which it's wrong.
- A pointer to the arena itself and a pointer to an arena of the same type allocated from it can't be told apart, so
  using one after the arena is freed is unverified.
- Threads are not considered.
