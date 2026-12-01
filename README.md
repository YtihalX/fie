# fie

fie is an early-stage project building a text editor. The long-term goal is
to combine the editor with coding agents. The architecture is not yet settled.

`Document` wraps the rope with byte-offset edits that keep the text valid
UTF-8. Row/column positions are planned for Tree-sitter integration.

## Current rope behavior

The implementation and tests live together in [src/rope.zig](src/rope.zig).

- **Rope edits use byte offsets.** `Rope` has no cursor; callers supply the
  offset or range for each edit.
- **Newlines and lines are different counts.** `Summary.lines` counts LF
  bytes; `Rope.lineCount()` adds one. An empty buffer has one line,
  and a trailing LF starts another empty line.
- **Tree metadata follows the children.** Leaves hold byte chunks. Internal
  nodes cache left-subtree and total byte and LF counts, plus height. Byte
  lookup and AVL balancing rely on refreshing those caches after edits.
- **Failed pastes leave text unchanged.** The allocation-failure
  test covers a multi-chunk paste in the middle of the buffer. That path
  reserves join nodes before splitting the live tree.

The [build file](build.zig) wires up tests and a
[node allocation benchmark](src/bench/node_alloc.zig). The benchmark compares
pooled and direct node allocation; it does not measure editing speed.

## Current document behavior

The implementation and tests live together in
[src/document.zig](src/document.zig).

- **Edits keep the text valid UTF-8.** Offsets are bytes and ranges are
  half-open. Initial and inserted text must be valid UTF-8, and every
  offset must fall on a code-point boundary.
- **Only nonempty edits are changes.** A valid empty insert or delete
  returns `null`. A nonempty edit advances `version` once, sets `dirty`,
  and returns a `Change` with the edited byte span before and after.
  `Change` carries no text.
- **Failed edits leave the document unchanged.** This includes allocation
  failure and version overflow.
- **Slices are copies.** `slice` allocates with the caller's allocator, and
  the caller frees the result.
