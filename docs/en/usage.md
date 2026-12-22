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
- `Unverified`: the code isn't understood, or a called procedure has neither a body in the checked package nor an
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
- An [annotation](annotations.md) is inferred for each procedure of the checked package: where its parameters flow and
  which of them it frees. Its callers use it like a written one. Recursive procedures are repeated until nothing
  changes.
- A pointer can't be stored where it would outlive its target. This rule is stricter than the paper.

## Limitations

- Arenas can be freed only at the end of a block or `defer`. Freeing in the middle of a block is unverified. The end of
  a `when` block counts as the middle, and so does freeing followed by `break` or `continue`.
- Freeing `context.allocator`, `context.temp_allocator` or a global arena is unverified.
- Procedures from other packages need annotations, their bodies are not checked.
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
