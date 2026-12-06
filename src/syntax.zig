const std = @import("std");
const ts = @import("tree-sitter");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const Range = document.Range;
const Rope = @import("rope.zig").Rope;
const highlight = @import("highlight.zig");
const HighlightId = highlight.HighlightId;
const Highlight = highlight.Highlight;

/// A language and its highlight query, shared by every document in that
/// language. The language must outlive the grammar.
pub const Grammar = struct {
    language: *const ts.Language,
    query: *ts.Query,
    /// Indexed by query capture index. Null for a capture that names no
    /// `HighlightId`, such as `@spell`; `Syntax` ignores those captures.
    capture_ids: []const ?HighlightId,
    /// Indexed by pattern index: the text checks every match of that
    /// pattern must pass.
    predicates: []const []const Predicate,
    /// Owns `capture_ids`, `predicates` and the patterns they hold. Predicate
    /// strings point into `query`.
    arena: std.heap.ArenaAllocator.State,

    /// Compile `highlights_source` for `language`. Fails with
    /// `error.UnsupportedPredicate` for a predicate or directive other than
    /// `#eq?`, `#any-of?`, `#lua-match?` and `#set!`, and with
    /// `error.UnsupportedPattern` for a `#lua-match?` pattern outside the
    /// subset `LuaPattern` supports.
    pub fn init(gpa: Allocator, language: *const ts.Language, highlights_source: []const u8) !Grammar {
        var error_offset: u32 = 0;
        const query = try ts.Query.create(language, highlights_source, &error_offset);
        errdefer query.destroy();

        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const arena_gpa = arena.allocator();

        const capture_ids = try arena_gpa.alloc(?HighlightId, query.captureCount());
        for (capture_ids, 0..) |*id, index| {
            id.* = HighlightId.fromCaptureName(query.captureNameForId(@intCast(index)).?);
        }

        const predicates = try arena_gpa.alloc([]const Predicate, query.patternCount());
        for (predicates, 0..) |*pattern_predicates, index| {
            pattern_predicates.* = try parsePredicates(arena_gpa, query, @intCast(index));
        }

        return .{
            .language = language,
            .query = query,
            .capture_ids = capture_ids,
            .predicates = predicates,
            .arena = arena.state,
        };
    }

    pub fn deinit(self: *Grammar, gpa: Allocator) void {
        self.arena.promote(gpa).deinit();
        self.query.destroy();
        self.* = undefined;
    }
};

/// A document's syntax tree, parsed when the `Syntax` is created. Nothing
/// updates the tree after edits yet.
pub const Syntax = struct {
    grammar: *const Grammar,
    parser: *ts.Parser,
    tree: *ts.Tree,
    /// The `Document.version` the tree reflects.
    version: u64,
    cursor: *ts.QueryCursor,
    /// Buffers `highlights` reuses between calls.
    captures: std.ArrayList(Capture) = .empty,
    open: std.ArrayList(u32) = .empty,
    text: std.ArrayList(u8) = .empty,

    const Capture = struct {
        start: u32,
        end: u32,
        pattern: u16,
        id: HighlightId,

        /// Outer nodes before the nodes inside them, and earlier patterns
        /// before later ones on the same range.
        fn lessThan(_: void, a: Capture, b: Capture) bool {
            if (a.start != b.start) return a.start < b.start;
            if (a.end != b.end) return a.end > b.end;
            return a.pattern < b.pattern;
        }
    };

    /// Parse all of `doc`, reading the rope in place. Fails with
    /// `error.DocumentTooLarge` past 4 GiB, the limit of tree-sitter's 32-bit
    /// byte offsets.
    pub fn init(grammar: *const Grammar, doc: *const Document) !Syntax {
        if (doc.len() > std.math.maxInt(u32)) return error.DocumentTooLarge;
        const parser = ts.Parser.create();
        errdefer parser.destroy();
        try parser.setLanguage(grammar.language);
        // Parsing fails only without a language or after cancellation, and
        // this parser has a language and no progress callback.
        const tree = parser.parse(.{ .payload = @constCast(&doc.rope), .read = readRope }, null).?;
        return .{
            .grammar = grammar,
            .parser = parser,
            .tree = tree,
            .version = doc.version,
            .cursor = ts.QueryCursor.create(),
        };
    }

    pub fn deinit(self: *Syntax, gpa: Allocator) void {
        self.captures.deinit(gpa);
        self.open.deinit(gpa);
        self.text.deinit(gpa);
        self.cursor.destroy();
        self.tree.destroy();
        self.parser.destroy();
        self.* = undefined;
    }

    /// Replace `out` with the highlights in `range`, which must end at or
    /// before `doc.len()`. Spans are sorted, don't overlap, and are cut to fit
    /// inside `range`; adjacent spans with the same id are merged. Where
    /// captures overlap, a node inside another wins over it, and on the same
    /// byte range the later pattern wins. `doc` must be at `self.version`.
    pub fn highlights(
        self: *Syntax,
        gpa: Allocator,
        doc: *const Document,
        range: Range,
        out: *std.ArrayList(Highlight),
    ) !void {
        std.debug.assert(doc.version == self.version);
        if (range.start > range.end or range.end > doc.len()) return error.InvalidRange;
        out.clearRetainingCapacity();
        if (range.start == range.end) return;

        self.captures.clearRetainingCapacity();
        // Checked above: start <= end, and both fit in u32 because the
        // document is unchanged since `init`.
        self.cursor.setByteRange(@intCast(range.start), @intCast(range.end)) catch unreachable;
        self.cursor.exec(self.grammar.query, self.tree.rootNode());
        while (self.cursor.nextMatch()) |match| {
            if (!try self.passesPredicates(gpa, &doc.rope, match)) continue;
            for (match.captures) |capture| {
                const id = self.grammar.capture_ids[capture.index] orelse continue;
                const start = capture.node.startByte();
                const end = capture.node.endByte();
                if (start == end or end <= range.start or start >= range.end) continue;
                try self.captures.append(gpa, .{
                    .start = start,
                    .end = end,
                    .pattern = match.pattern_index,
                    .id = id,
                });
            }
        }
        // Stable, so captures of one match on the same node keep their order.
        std.mem.sort(Capture, self.captures.items, {}, Capture.lessThan);

        // Walk the captures with a stack of the ones still open. Each capture
        // paints over the one below it until it ends.
        const captures = self.captures.items;
        var painter: Painter = .{ .gpa = gpa, .range = range, .out = out };
        self.open.clearRetainingCapacity();
        for (captures, 0..) |capture, index| {
            while (self.open.getLastOrNull()) |top| {
                if (captures[top].end > capture.start) break;
                try painter.paintTo(captures[top].end, captures[top].id);
                _ = self.open.pop();
            }
            if (self.open.getLastOrNull()) |top| try painter.paintTo(capture.start, captures[top].id);
            painter.pos = @max(painter.pos, capture.start);
            try self.open.append(gpa, @intCast(index));
        }
        while (self.open.pop()) |top| try painter.paintTo(captures[top].end, captures[top].id);
    }

    fn passesPredicates(self: *Syntax, gpa: Allocator, rope: *const Rope, match: ts.Query.Match) !bool {
        for (self.grammar.predicates[match.pattern_index]) |predicate| {
            for (match.captures) |capture| {
                if (capture.index != predicate.capture) continue;
                if (!predicate.passes(try self.nodeText(gpa, rope, capture.node))) return false;
            }
        }
        return true;
    }

    /// The node's text, read in place when one rope leaf holds all of it.
    fn nodeText(self: *Syntax, gpa: Allocator, rope: *const Rope, node: ts.Node) ![]const u8 {
        const start = node.startByte();
        const len = node.endByte() - start;
        const chunk = rope.chunkAt(start);
        if (chunk.len >= len) return chunk[0..len];
        try self.text.resize(gpa, len);
        rope.copyRange(start, self.text.items);
        return self.text.items;
    }
};

/// Appends spans in order, cut to `range`, merging a span into the previous
/// one when they touch and share an id.
const Painter = struct {
    gpa: Allocator,
    range: Range,
    out: *std.ArrayList(Highlight),
    /// Bytes before `pos` are already painted or left unhighlighted.
    pos: usize = 0,

    fn paintTo(self: *Painter, end: usize, id: HighlightId) !void {
        const start = @max(self.pos, self.range.start);
        const stop = @min(end, self.range.end);
        self.pos = @max(self.pos, end);
        if (start >= stop) return;
        if (self.out.items.len > 0) {
            const last = &self.out.items[self.out.items.len - 1];
            if (last.id == id and last.range.end == start) {
                last.range.end = stop;
                return;
            }
        }
        try self.out.append(self.gpa, .{ .range = .{ .start = start, .end = stop }, .id = id });
    }
};

/// Tree-sitter's read callback: the rest of the rope leaf at `byte_index`,
/// or an empty chunk at or past the end.
fn readRope(payload: ?*anyopaque, byte_index: u32, _: ts.Point, bytes_read: *u32) callconv(.c) [*c]const u8 {
    const rope: *const Rope = @ptrCast(@alignCast(payload.?));
    const chunk = if (byte_index < rope.length()) rope.chunkAt(byte_index) else "";
    bytes_read.* = @intCast(chunk.len);
    return chunk.ptr;
}

/// A text check on one capture. A match passes when every node of that
/// capture passes; a match without the capture passes.
const Predicate = struct {
    capture: u32,
    check: union(enum) {
        eq: []const u8,
        any_of: []const []const u8,
        lua_match: LuaPattern,
    },

    fn passes(self: Predicate, text: []const u8) bool {
        return switch (self.check) {
            .eq => |expected| std.mem.eql(u8, text, expected),
            .any_of => |options| for (options) |option| {
                if (std.mem.eql(u8, text, option)) break true;
            } else false,
            .lua_match => |pattern| pattern.matches(text),
        };
    }
};

fn parsePredicates(arena: Allocator, query: *const ts.Query, pattern: u32) ![]const Predicate {
    var predicates: std.ArrayList(Predicate) = .empty;
    var steps = query.predicatesForPattern(pattern);
    while (steps.len > 0) {
        // Tree-sitter ends every predicate with a `done` step.
        const end = for (steps, 0..) |step, index| {
            if (step.type == .done) break index;
        } else unreachable;
        if (try parsePredicate(arena, query, steps[0..end])) |predicate| {
            try predicates.append(arena, predicate);
        }
        steps = steps[end + 1 ..];
    }
    return predicates.items;
}

/// Null for `#set!`, which is accepted and ignored.
fn parsePredicate(arena: Allocator, query: *const ts.Query, steps: []const ts.Query.PredicateStep) !?Predicate {
    if (steps.len == 0 or steps[0].type != .string) return error.UnsupportedPredicate;
    const name = query.stringValueForId(steps[0].value_id).?;
    if (std.mem.eql(u8, name, "set!")) return null;

    // Every supported predicate takes one capture and then strings.
    const args = steps[1..];
    if (args.len < 2 or args[0].type != .capture) return error.UnsupportedPredicate;
    const strings = try arena.alloc([]const u8, args.len - 1);
    for (args[1..], strings) |arg, *string| {
        if (arg.type != .string) return error.UnsupportedPredicate;
        string.* = query.stringValueForId(arg.value_id) orelse "";
    }

    const capture = args[0].value_id;
    if (std.mem.eql(u8, name, "eq?") and strings.len == 1) {
        return .{ .capture = capture, .check = .{ .eq = strings[0] } };
    } else if (std.mem.eql(u8, name, "any-of?")) {
        return .{ .capture = capture, .check = .{ .any_of = strings } };
    } else if (std.mem.eql(u8, name, "lua-match?") and strings.len == 1) {
        return .{ .capture = capture, .check = .{ .lua_match = try LuaPattern.compile(arena, strings[0]) } };
    }
    return error.UnsupportedPredicate;
}

/// A Lua pattern limited to literal bytes, `[...]` sets of bytes and byte
/// ranges, `*` and `+` after an item, and `^` and `$` anchors. Like Lua's
/// `string.find`, an unanchored pattern may match anywhere in the text.
const LuaPattern = struct {
    anchored_start: bool,
    anchored_end: bool,
    items: []const Item,

    const Item = struct {
        bytes: std.StaticBitSet(256),
        repeat: enum { one, zero_or_more, one_or_more },
    };

    /// Fails with `error.UnsupportedPattern` for anything outside the subset.
    fn compile(arena: Allocator, source: []const u8) !LuaPattern {
        var rest = source;
        const anchored_start = std.mem.startsWith(u8, rest, "^");
        if (anchored_start) rest = rest[1..];
        const anchored_end = std.mem.endsWith(u8, rest, "$");
        if (anchored_end) rest = rest[0 .. rest.len - 1];

        var items: std.ArrayList(Item) = .empty;
        var i: usize = 0;
        while (i < rest.len) {
            var bytes: std.StaticBitSet(256) = .empty;
            switch (rest[i]) {
                '[' => {
                    i += 1;
                    // Negated sets and a leading literal ']' are unsupported.
                    if (i < rest.len and (rest[i] == '^' or rest[i] == ']')) return error.UnsupportedPattern;
                    while (true) {
                        if (i >= rest.len or rest[i] == '%') return error.UnsupportedPattern;
                        const low = rest[i];
                        if (low == ']') break;
                        if (i + 2 < rest.len and rest[i + 1] == '-' and rest[i + 2] != ']') {
                            const high = rest[i + 2];
                            if (high == '%') return error.UnsupportedPattern;
                            // Like Lua, a reversed range matches nothing.
                            if (low <= high) bytes.setRangeValue(.{ .start = low, .end = @as(usize, high) + 1 }, true);
                            i += 3;
                        } else {
                            bytes.set(low);
                            i += 1;
                        }
                    }
                    i += 1;
                },
                '^', '$', '*', '+', '?', '-', '.', '%', '(', ')', ']' => return error.UnsupportedPattern,
                else => |byte| {
                    bytes.set(byte);
                    i += 1;
                },
            }
            var item: Item = .{ .bytes = bytes, .repeat = .one };
            if (i < rest.len and (rest[i] == '*' or rest[i] == '+')) {
                item.repeat = if (rest[i] == '*') .zero_or_more else .one_or_more;
                i += 1;
            }
            try items.append(arena, item);
        }
        return .{ .anchored_start = anchored_start, .anchored_end = anchored_end, .items = items.items };
    }

    fn matches(self: LuaPattern, text: []const u8) bool {
        if (self.anchored_start) return self.matchFrom(self.items, text, 0);
        for (0..text.len + 1) |start| {
            if (self.matchFrom(self.items, text, start)) return true;
        }
        return false;
    }

    fn matchFrom(self: LuaPattern, items: []const Item, text: []const u8, start: usize) bool {
        if (items.len == 0) return !self.anchored_end or start == text.len;
        const item = items[0];
        const max: usize = if (item.repeat == .one) 1 else text.len - start;
        var count: usize = 0;
        while (count < max and start + count < text.len and item.bytes.isSet(text[start + count])) count += 1;
        const min: usize = if (item.repeat == .zero_or_more) 0 else 1;
        // Like Lua, try the longest run first and back off one byte at a time.
        while (count >= min) : (count -= 1) {
            if (self.matchFrom(items[1..], text, start + count)) return true;
            if (count == 0) break;
        }
        return false;
    }
};

extern fn tree_sitter_zig() callconv(.c) *const ts.Language;

/// Highlight `source` with `query_source` and render each span as
/// "text=id" on its own line, with a leading newline so tests can look up
/// one span as "\ntext=id\n".
fn renderHighlights(query_source: []const u8, source: []const u8, range: ?Range) ![]u8 {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, tree_sitter_zig(), query_source);
    defer grammar.deinit(gpa);
    var doc = try Document.init(source, gpa);
    defer doc.deinit();
    var syntax = try Syntax.init(&grammar, &doc);
    defer syntax.deinit(gpa);
    var spans: std.ArrayList(Highlight) = .empty;
    defer spans.deinit(gpa);
    try syntax.highlights(gpa, &doc, range orelse .{ .start = 0, .end = doc.len() }, &spans);

    var rendered: std.ArrayList(u8) = .empty;
    errdefer rendered.deinit(gpa);
    try rendered.append(gpa, '\n');
    for (spans.items) |span| {
        try rendered.print(gpa, "{s}={t}\n", .{ source[span.range.start..span.range.end], span.id });
    }
    return rendered.toOwnedSlice(gpa);
}

fn expectSpans(rendered: []const u8, comptime spans: []const u8) !void {
    if (std.mem.indexOf(u8, rendered, "\n" ++ spans ++ "\n") == null) {
        std.debug.print("expected spans\n{s}\nin{s}", .{ spans, rendered });
        return error.TestUnexpectedResult;
    }
}

const zig_highlights = @embedFile("zig_highlights");

test "Syntax gives a node the id of the last pattern whose predicates pass" {
    const rendered = try renderHighlights(zig_highlights,
        \\const std = @import("std");
        \\const Foo = 1;
        \\const FOO_BAR = 2;
        \\fn foo() void {
        \\    _ = x;
        \\}
    , null);
    defer std.testing.allocator.free(rendered);

    // `foo` also matches `@variable`; its `@type`, `@constant` and
    // `@variable.builtin` patterns fail their predicates.
    try expectSpans(rendered, "foo=function");
    // `#lua-match?`: both patterns pass for `FOO_BAR`, and the later wins.
    try expectSpans(rendered, "Foo=type");
    try expectSpans(rendered, "FOO_BAR=constant");
    // `#eq?` beats `@type`, whose pattern also matches `_`.
    try expectSpans(rendered, "_=variable.builtin");
    // `#any-of?` beats `@function.builtin`.
    try expectSpans(rendered, "std=module");
    try expectSpans(rendered, "@import=keyword.import");
}

test "Syntax splits a node around the nodes inside it" {
    const rendered = try renderHighlights(zig_highlights, "const s = \"a\\nb\";", null);
    defer std.testing.allocator.free(rendered);
    try expectSpans(rendered, "\"a=string\n\\n=string.escape\nb\"=string");
}

test "Syntax ignores captures that name no highlight id" {
    // `(comment) @comment @spell`: `@spell` would otherwise win the span.
    const rendered = try renderHighlights(zig_highlights, "// hi\n//! doc\n", null);
    defer std.testing.allocator.free(rendered);
    try expectSpans(rendered, "// hi=comment");
    try expectSpans(rendered, "//! doc=comment.documentation");
}

test "Syntax cuts spans to the requested range" {
    const rendered = try renderHighlights(zig_highlights, "fn foo() void{}", .{ .start = 1, .end = 5 });
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings("\nn=keyword.function\nfo=function\n", rendered);

    try std.testing.expectError(
        error.InvalidRange,
        renderHighlights(zig_highlights, "fn foo() void{}", .{ .start = 0, .end = 16 }),
    );
}

test "Syntax matches Lua patterns like Lua" {
    const rendered = try renderHighlights(
        \\((identifier) @function (#lua-match? @function "^[a-z]*o$"))
        \\((identifier) @type (#lua-match? @type "ar"))
    , "const foo = bar;", null);
    defer std.testing.allocator.free(rendered);
    // `[a-z]*` first takes all of "foo", then backs off so `o` can match;
    // the unanchored "ar" matches inside "bar".
    try std.testing.expectEqualStrings("\nfoo=function\nbar=type\n", rendered);
}

test "Grammar rejects predicates and patterns it cannot check" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedPredicate, Grammar.init(gpa, tree_sitter_zig(),
        \\((identifier) @variable (#match? @variable "^a"))
    ));
    try std.testing.expectError(error.UnsupportedPattern, Grammar.init(gpa, tree_sitter_zig(),
        \\((identifier) @variable (#lua-match? @variable "^%a"))
    ));
}
