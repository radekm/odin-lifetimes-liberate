# Usage

Liberate finds pointers to memory of an arena which may be used after the arena is freed. It checks each procedure on
its own and needs no changes of the checked code. The method is based on the paper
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
	return n // Error: the returned value may point to `arena`, which is freed by `defer` on line 4
}
```

There are two kinds of messages:

- `Error`: a pointer may outlive the memory it points to.
- `Unverified`: the code isn't understood, or a called procedure has no [annotation](annotations.md). The uncertain
  value is then assumed to be harmless, so errors which follow from it are not reported.

Exit codes are 0 (nothing found), 1 (errors), 2 (only unverified code) and 3 (the check could not run).

## How it works

- Each variable has a set of variables whose memory can be reached through it. Memory allocated from an arena belongs to
  the variable of the arena.
- An allocator is an ordinary value, so `new(T, a)` reaches whatever `a` reaches.
- The sets only grow, and the procedure is walked until they stop growing. The order of statements doesn't matter and
  no control flow graph is needed.
- An arena is freed at the end of the block with `defer free_all(a)`. Local variables end with their block too.
- A pointer can't be stored where it would outlive its target. This rule is stricter than the paper.

## Limitations

- Arenas can be freed only by the last call of a `defer`. Freeing in the middle of a block is unverified.
- Freeing an arena which came from the caller is unverified. This includes `context.temp_allocator`.
- `free` and `delete` of single allocations are ignored, and so is memory which a growing array or map leaves behind.
- Annotations are trusted, they are not checked against bodies of procedures.
- A slice made for variadic arguments is assumed not to be kept by the called procedure.
- Memory of a local arena which is never freed is considered lost at the end of the arena's block.
- Procedures are checked independently, so storing one parameter to memory of another isn't reported in the callee. The
  caller needs an annotation for such a call.
- Threads are not considered.
