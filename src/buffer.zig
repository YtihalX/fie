const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const Range = document.Range;
const Change = document.Change;
const Highlight = @import("highlight.zig").Highlight;
const Grammar = @import("syntax.zig").Grammar;
const Syntax = @import("syntax.zig").Syntax;
const selection = @import("selection.zig");
const Selection = selection.Selection;
const Selections = selection.Selections;
const Motion = selection.Motion;
const command = @import("command.zig");

/// One selection set in a `Buffer`. Ids are never reused.
pub const SelectionsId = enum(u32) { _ };

/// What `Buffer.run` does at one selection set.
pub const Command = union(enum) {
    delete,
    delete_backward,
    insert: []const u8,
    move: struct { motion: Motion, extend: bool },
};

/// A document and everything that follows its edits: its syntax tree, when
/// it has a language, and one selection set per view or agent. Edit it only
/// through `run`, which passes every command's changes to all of them.
pub const Buffer = struct {
    gpa: Allocator,
    /// Read it freely; edit it only through `run`.
    document: Document,
    /// Null when the buffer has no language.
    syntax: ?Syntax,
    selection_sets: std.array_hash_map.Auto(SelectionsId, Selections),
    next_id: u32,
    /// One command's changes, kept between commands for their capacity.
    changes: std.ArrayList(Change),

    /// Hold `text`, which must be valid UTF-8, with no selection sets.
    /// `grammar`, when given, must outlive the buffer.
    pub fn init(gpa: Allocator, text: []const u8, grammar: ?*const Grammar) !Buffer {
        var doc = try Document.init(text, gpa);
        errdefer doc.deinit();
        return .{
            .gpa = gpa,
            .document = doc,
            .syntax = if (grammar) |language| try Syntax.init(language, &doc) else null,
            .selection_sets = .empty,
            .next_id = 0,
            .changes = .empty,
        };
    }

    pub fn deinit(self: *Buffer) void {
        for (self.selection_sets.values()) |*set| set.deinit(self.gpa);
        self.selection_sets.deinit(self.gpa);
        self.changes.deinit(self.gpa);
        if (self.syntax) |*syn| syn.deinit(self.gpa);
        self.document.deinit();
        self.* = undefined;
    }

    /// Add a selection set holding `initial`, whose offsets must be
    /// code-point boundaries in the text.
    pub fn addSelectionSet(self: *Buffer, initial: Selection) Allocator.Error!SelectionsId {
        const id: SelectionsId = @fromBackingInt(@intCast(self.next_id));
        var set = try Selections.init(self.gpa, &self.document, initial);
        errdefer set.deinit(self.gpa);
        try self.selection_sets.putNoClobber(self.gpa, id, set);
        self.next_id += 1;
        return id;
    }

    pub fn removeSelections(self: *Buffer, id: SelectionsId) void {
        var removed = self.selection_sets.fetchSwapRemove(id).?;
        removed.value.deinit(self.gpa);
    }

    pub fn selections(self: *const Buffer, id: SelectionsId) *const Selections {
        return self.selection_sets.getPtr(id).?;
    }

    /// Add `sel` to the selection set `id` as its primary, as
    /// `Selections.add` does.
    pub fn addSelection(self: *Buffer, id: SelectionsId, sel: Selection) Allocator.Error!void {
        try self.selection_sets.getPtr(id).?.add(self.gpa, &self.document, sel);
    }

    /// Run `cmd` at the selection set `id`. Its changes then go to every
    /// other selection set and to the syntax tree, also when it fails
    /// partway, before its result is returned.
    pub fn run(self: *Buffer, id: SelectionsId, cmd: Command) !void {
        const own = self.selection_sets.getPtr(id).?;
        const doc = &self.document;
        switch (cmd) {
            .move => |move| return own.move(doc, move.motion, move.extend),
            // Keep a document with a syntax tree within Tree-sitter's
            // 32-bit offsets, so the tree can always follow it.
            .insert => |text| if (self.syntax != null) {
                const growth = std.math.mul(usize, text.len, own.items.items.len) catch return error.DocumentTooLarge;
                const length = std.math.add(usize, doc.len(), growth) catch return error.DocumentTooLarge;
                if (length > std.math.maxInt(u32)) return error.DocumentTooLarge;
            },
            .delete, .delete_backward => {},
        }

        self.changes.clearRetainingCapacity();
        defer self.follow(id);
        switch (cmd) {
            .delete => try command.delete(self.gpa, doc, own, &self.changes),
            .delete_backward => try command.deleteBackward(self.gpa, doc, own, &self.changes),
            .insert => |text| try command.insert(self.gpa, doc, own, text, &self.changes),
            .move => unreachable,
        }
    }

    /// Replace `out` with the highlights in `range`, as `Syntax.highlights`
    /// gives them. A buffer without a language has none.
    pub fn highlights(self: *Buffer, range: Range, out: *std.ArrayList(Highlight)) !void {
        if (self.syntax) |*syn| return syn.highlights(self.gpa, &self.document, range, out);
        if (range.start > range.end or range.end > self.document.len()) return error.InvalidRange;
        out.clearRetainingCapacity();
    }

    /// Pass the last command's changes to everything but the selection set
    /// `author`, which the command placed itself.
    fn follow(self: *Buffer, author: SelectionsId) void {
        for (self.selection_sets.keys(), self.selection_sets.values()) |id, *set| {
            if (id != author) set.map(&self.document, self.changes.items);
        }
        // `run` keeps a document with a syntax tree under 4 GiB.
        if (self.syntax) |*syn| syn.edit(&self.document, self.changes.items) catch unreachable;
    }
};

const ts = @import("tree-sitter");
extern fn tree_sitter_zig() callconv(.c) *const ts.Language;
const zig_highlights = @embedFile("zig_highlights");

fn expectText(doc: *const Document, expected: []const u8) !void {
    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

fn expectSelections(selections: *const Selections, expected: []const Selection) !void {
    try std.testing.expectEqualSlices(Selection, expected, selections.items.items);
}

test "Buffer passes a command's changes to every selection set and the tree" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, tree_sitter_zig(), zig_highlights);
    defer grammar.deinit(gpa);

    // Bytes: "const ab = 1;" at 0-12 with LF at 13, and "const cd = ab;" at
    // 14-27 with its `ab` at 25-26.
    var buffer = try Buffer.init(gpa, "const ab = 1;\nconst cd = ab;\n", &grammar);
    defer buffer.deinit();
    const user = try buffer.addSelectionSet(.{ .anchor = 25, .head = 26 });
    const agent = try buffer.addSelectionSet(.{ .anchor = 6, .head = 8 });

    // The agent renames the first `ab` to `AB`.
    try buffer.run(agent, .delete);
    try buffer.run(agent, .{ .insert = "AB" });
    try expectText(&buffer.document, "const AB = 1;\nconst cd = ab;\n");
    try expectSelections(buffer.selections(agent), &.{.{ .anchor = 8, .head = 9 }});
    // The user's cursor stays on the 'a' of the second `ab`.
    try expectSelections(buffer.selections(user), &.{.{ .anchor = 25, .head = 26 }});

    // The tree follows, so `#lua-match?` now makes `AB` a constant.
    try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);
    var spans: std.ArrayList(Highlight) = .empty;
    defer spans.deinit(gpa);
    try buffer.highlights(.{ .start = 6, .end = 8 }, &spans);
    try std.testing.expectEqualSlices(Highlight, &.{.{ .range = .{ .start = 6, .end = 8 }, .id = .constant }}, spans.items);

    // A removed set's id isn't reused, and commands run without it.
    buffer.removeSelections(user);
    const again = try buffer.addSelectionSet(.point(0));
    try std.testing.expect(again != user and again != agent);
    try buffer.run(agent, .delete_backward);
    try expectText(&buffer.document, "const A = 1;\nconst cd = ab;\n");
    try expectSelections(buffer.selections(again), &.{.{ .anchor = 0, .head = 1 }});
}

test "Buffer moves one selection set and edits text without a language" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abc", null);
    defer buffer.deinit();
    const mover = try buffer.addSelectionSet(.{ .anchor = 0, .head = 1 });
    const watcher = try buffer.addSelectionSet(.{ .anchor = 2, .head = 3 });

    // Moving changes no text, and only its own set.
    try buffer.run(mover, .{ .move = .{ .motion = .{ .right = 1 }, .extend = false } });
    try std.testing.expectEqual(0, buffer.document.version);
    try expectSelections(buffer.selections(mover), &.{.{ .anchor = 1, .head = 2 }});
    try expectSelections(buffer.selections(watcher), &.{.{ .anchor = 2, .head = 3 }});

    try buffer.run(mover, .delete);
    try expectText(&buffer.document, "ac");
    try expectSelections(buffer.selections(watcher), &.{.{ .anchor = 1, .head = 2 }});

    var spans: std.ArrayList(Highlight) = .empty;
    defer spans.deinit(gpa);
    try buffer.highlights(.{ .start = 0, .end = 2 }, &spans);
    try std.testing.expectEqual(0, spans.items.len);
    try std.testing.expectError(error.InvalidRange, buffer.highlights(.{ .start = 0, .end = 3 }, &spans));
}

test "Buffer keeps every observer in step when a command fails" {
    const gpa = std.testing.allocator;
    var grammar = try Grammar.init(gpa, tree_sitter_zig(), zig_highlights);
    defer grammar.deinit(gpa);

    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn typeEverywhere(alloc: Allocator, language: *const Grammar) !void {
            // Cursors at four offsets, and another set's on 'a' to 'd' right
            // after them. The long text splits rope leaves as it goes in.
            const at = [_]usize{ 100, 900, 1700, 2500 };
            var text: [3000]u8 = @splat(' ');
            for (at, "abcd") |offset, mark| text[offset + 1] = mark;
            var buffer = try Buffer.init(alloc, &text, language);
            defer buffer.deinit();
            const own = try buffer.addSelectionSet(.point(at[0]));
            const other = try buffer.addSelectionSet(.point(at[0] + 1));
            for (at[1..]) |offset| {
                try buffer.addSelection(own, .point(offset));
                try buffer.addSelection(other, .point(offset + 1));
            }

            const typed: [600]u8 = @splat('x');
            const result = buffer.run(own, .{ .insert = &typed });
            try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);
            try std.testing.expectEqual(at.len, buffer.selections(other).items.items.len);
            for (buffer.selections(other).items.items, "abcd") |theirs, mark| {
                try std.testing.expectEqual(mark, buffer.document.rope.byteAt(theirs.range().start));
            }
            return result;
        }
    }.typeEverywhere, .{&grammar});
}
