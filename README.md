# fie

fie is an early-stage project building a text editor. The long-term goal is
to combine the editor with coding agents. The architecture is not yet settled.

`Document` wraps the rope with byte-offset edits that keep the text valid
UTF-8. `Rope` and `Document` convert byte offsets to and from row/column
points, which Tree-sitter edits will need. `Syntax` parses a document with
Tree-sitter and turns highlight query captures into non-overlapping
highlight spans.

## Current rope behavior

The implementation and tests live together in [src/rope.zig](src/rope.zig).

- **Rope edits use byte offsets.** `Rope` has no cursor; callers supply the
  offset or range for each edit.
- **Newlines and lines are different counts.** `Summary.lines` counts LF
  bytes; `Rope.lineCount()` adds one. An empty buffer has one line,
  and a trailing LF starts another empty line.
- **Points count rows by LF and columns by byte.** Both are zero-based, and
  a CR before an LF is the last column byte of its row. `offsetToPoint`
  and `pointToOffset` assert valid input. Each walks the tree at most twice
  and scans one leaf, so it takes O(log n) time.
- **Tree metadata follows the children.** Leaves hold byte chunks. Internal
  nodes cache left-subtree and total byte and LF counts, plus height. Byte
  lookup, point conversion, and AVL balancing rely on refreshing those
  caches after edits.
- **Failed pastes leave text unchanged.** The allocation-failure
  test covers a multi-chunk paste in the middle of the buffer. That path
  reserves join nodes before splitting the live tree.
- **Leaves can be read in place.** `chunkAt` returns the bytes from an
  offset to the end of its leaf without copying. Any edit invalidates the
  result.

The [build file](build.zig) wires up tests and a
[node allocation benchmark](src/bench/node_alloc.zig). The benchmark compares
pooled and direct node allocation; it does not measure editing speed. The
build also compiles the vendored Tree-sitter Zig grammar into the library
and exposes its highlight query as the `zig_highlights` import.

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
- **Point conversions check their input.** `offsetToPoint` returns
  `InvalidOffset` for an offset past the end or inside a code point.
  `pointToOffset` returns `InvalidPoint` for a missing row, a column past
  the row's LF or the end of the text, or a column inside a code point.

## Current highlight ids

The ids and tests live in [src/highlight.zig](src/highlight.zig).

- **Ids don't depend on a language or a theme.** `HighlightId` tags are
  nvim-treesitter's standard highlight capture names, plus the parents
  `punctuation`, `markup` and `diff`.
- **Capture names fall back by dotted prefix.** `fromCaptureName` returns
  the id for the longest prefix that names one, so `keyword.storage` maps
  to `keyword`. A name with no such prefix, such as `spell`, maps to null.
- **Every dotted id has a parent id.** `parent` drops the last segment,
  and the build fails if that parent is not an id.
- **A `Highlight` is a byte range with one id.** The range is a
  `document.Range`.

## Current syntax behavior

The implementation and tests live together in [src/syntax.zig](src/syntax.zig).
The tests use the vendored Zig grammar and its highlight query.

- **A `Grammar` is one language and its highlight query.** Documents in
  that language share it. Each capture maps to a `HighlightId` through
  `fromCaptureName`; captures with no id, such as `@spell`, are ignored.
- **fie checks predicates; Tree-sitter does not.** `Grammar.init` accepts
  `#eq?`, `#any-of?` and `#lua-match?` on one capture. It accepts and
  ignores `#set!`, so `priority` has no effect. Any other predicate or
  directive fails with `UnsupportedPredicate`.
- **`#lua-match?` supports part of Lua's pattern syntax.** Literal bytes,
  `[...]` sets with ranges, `*` and `+`, and `^` and `$` anchors work as in
  Lua: a repeat tries the longest run first, and an unanchored pattern
  matches anywhere. Anything else fails with `UnsupportedPattern`.
- **`Syntax` parses its document once.** It reads the rope in place and
  records the document version. Nothing updates the tree after edits yet,
  so `highlights` asserts the version is unchanged. A document over 4 GiB
  fails with `DocumentTooLarge`, because Tree-sitter offsets are 32-bit.
- **Highlights don't overlap.** `highlights` returns the spans in a range,
  sorted and cut to the range, with adjacent spans of the same id merged.
  A node inside another wins over it. On the same byte range the later
  pattern in the query wins, as nvim-treesitter queries expect. A range
  past the end fails with `InvalidRange`.
- **Zig allocators don't track Tree-sitter memory.** The parser, tree,
  query and cursor allocate with Tree-sitter's libc allocator.
