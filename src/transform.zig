const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const ByteOffset = document.ByteOffset;
const Range = document.Range;
const selection = @import("selection.zig");
const Selection = selection.Selection;
const Selections = selection.Selections;
const Motion = selection.Motion;
const Transaction = @import("history.zig").Transaction;

// An editing command either transforms selections or transforms the text
// addressed by those selections: a `SelectionTransform` or a
// `TextTransform`.

/// Changes selections; reads the text, never changes it.
pub const SelectionTransform = union(enum) {
    move: struct { motion: Motion, extend: bool },

    pub fn apply(self: SelectionTransform, doc: *const Document, selections: *Selections) void {
        switch (self) {
            .move => |move| selections.move(doc, move.motion, move.extend),
        }
    }
};

/// At every selection, replaces the text `address` gives with `text`.
pub const TextTransform = struct {
    address: Address,
    /// Valid UTF-8; empty deletes.
    text: []const u8,

    /// The text a selection addresses.
    pub const Address = enum {
        /// The selection's own text.
        selection,
        /// The empty range at the selection's start.
        start,
        /// The character before the selection's start; empty at the start
        /// of the text.
        character_before,

        fn of(self: Address, doc: *const Document, sel: Selection) Range {
            const start = sel.range().start;
            return switch (self) {
                .selection => sel.range(),
                .start => .{ .start = start, .end = start },
                // Selections hold code-point boundaries.
                .character_before => .{ .start = doc.previousBoundary(start) catch unreachable, .end = start },
            };
        }
    };

    /// Delete every selection's text.
    pub const delete: TextTransform = .{ .address = .selection, .text = "" };
    /// Delete the character before every selection, as backspace does.
    pub const delete_backward: TextTransform = .{ .address = .character_before, .text = "" };

    /// Type `text` before every selection.
    pub fn insert(text: []const u8) TextTransform {
        return .{ .address = .start, .text = text };
    }

    /// Edit at every selection in `selections`, from the last to the first,
    /// through `tx`. An edit only shifts text after it, so each address can
    /// use its selection's offsets as they were; the addresses must not
    /// overlap. Then every selection keeps its own text: offsets after its
    /// replaced text shift, offsets at or before its start stay, and
    /// offsets inside it move to the end of the new text, so text that
    /// replaced part of a selection is in it. Other selections' edits move
    /// it as `Selection.map` does, and selections widen and merge as
    /// `Selections` requires. If an edit fails, the edits before it stay:
    /// `tx` lists them, every selection is placed for them, and the error
    /// is returned.
    pub fn apply(self: TextTransform, gpa: Allocator, doc: *Document, selections: *Selections, tx: *Transaction) !void {
        if (!std.unicode.utf8ValidateSlice(self.text)) return error.InvalidUtf8;
        const items = selections.items.items;
        const first = tx.changes.items.len;

        // Selections from `next` on are placed for every edit so far. The
        // ones before are as they were: every edit so far lies at or after
        // their addresses, which therefore still hold.
        var next = items.len;
        defer {
            // A selection the edits didn't reach follows them all, as
            // anyone else's selection would.
            for (items[0..next]) |*sel| {
                for (tx.changes.items[first..]) |change| sel.* = sel.map(change);
            }
            selections.widenAndMerge(doc);
        }
        var limit: ByteOffset = std.math.maxInt(ByteOffset);
        while (next > 0) {
            const own = items[next - 1];
            const range = self.address.of(doc, own);
            std.debug.assert(range.end <= limit);
            limit = range.start;

            const made = tx.changes.items.len;
            tx.replace(gpa, doc, range, self.text) catch |err| switch (err) {
                error.InvalidUtf8, error.InvalidOffset => unreachable,
                else => |e| return e,
            };
            var placed = own;
            for (tx.changes.items[first..made]) |change| placed = placed.map(change);
            if (tx.changes.items.len > made) placed = .{
                .anchor = keep(placed.anchor, range, self.text.len),
                .head = keep(placed.head, range, self.text.len),
            };
            for (items[next..]) |*sel| {
                for (tx.changes.items[made..]) |change| sel.* = sel.map(change);
            }
            items[next - 1] = placed;
            next -= 1;
        }
    }
};

/// Where `offset` goes when `range` of its own selection's text was
/// replaced by `len` bytes.
fn keep(offset: ByteOffset, range: Range, len: usize) ByteOffset {
    if (offset >= range.end) return offset - range.end + range.start + len;
    if (offset <= range.start) return offset;
    return range.start + len;
}

fn expectText(doc: *const Document, expected: []const u8) !void {
    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

fn expectSelections(selections: Selections, expected: []const Selection, primary: usize) !void {
    try std.testing.expectEqualSlices(Selection, expected, selections.items.items);
    try std.testing.expectEqual(primary, selections.primary);
}

test "delete removes every selection's text" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("0123456789", gpa);
    defer doc.deinit();
    var own = try Selections.init(gpa, &doc, .{ .anchor = 1, .head = 3 });
    defer own.deinit(gpa);
    try own.add(gpa, &doc, .{ .anchor = 7, .head = 5 });
    try own.add(gpa, &doc, .point(10));
    // Another user's cursors on '2', '4' and '8'.
    var other = try Selections.init(gpa, &doc, .{ .anchor = 2, .head = 3 });
    defer other.deinit(gpa);
    try other.add(gpa, &doc, .{ .anchor = 4, .head = 5 });
    try other.add(gpa, &doc, .{ .anchor = 8, .head = 9 });

    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try TextTransform.delete.apply(gpa, &doc, &own, &tx);
    other.map(&doc, tx.changes.items);

    try expectText(&doc, "034789");
    // Back to front; the empty selection at the end deletes nothing.
    try std.testing.expectEqual(2, tx.changes.items.len);
    try std.testing.expectEqual(Range{ .start = 5, .end = 7 }, Range{ .start = tx.changes.items[0].start, .end = tx.changes.items[0].old_end });
    try std.testing.expectEqual(Range{ .start = 1, .end = 3 }, Range{ .start = tx.changes.items[1].start, .end = tx.changes.items[1].old_end });
    try std.testing.expectEqualStrings("5612", tx.text.items);
    // Each selection is a cursor on the character after its text.
    try expectSelections(own, &.{ .{ .anchor = 1, .head = 2 }, .{ .anchor = 3, .head = 4 }, .point(6) }, 2);
    // The other cursors stay on '4' and '8'; the one on deleted '2' moves to
    // the next character, '3'.
    try expectSelections(other, &.{ .{ .anchor = 1, .head = 2 }, .{ .anchor = 2, .head = 3 }, .{ .anchor = 4, .head = 5 } }, 2);
}

test "insert types before every selection" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("0123456789", gpa);
    defer doc.deinit();
    var own = try Selections.init(gpa, &doc, .{ .anchor = 1, .head = 3 });
    defer own.deinit(gpa);
    try own.add(gpa, &doc, .{ .anchor = 6, .head = 4 });
    try own.add(gpa, &doc, .point(10));
    // Another user's cursor on '3', right before where 'x' goes in.
    var other = try Selections.init(gpa, &doc, .{ .anchor = 3, .head = 4 });
    defer other.deinit(gpa);

    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try TextTransform.insert("x").apply(gpa, &doc, &own, &tx);
    other.map(&doc, tx.changes.items);
    try expectText(&doc, "0x123x456789x");
    try expectSelections(own, &.{ .{ .anchor = 2, .head = 4 }, .{ .anchor = 8, .head = 6 }, .point(13) }, 2);
    try expectSelections(other, &.{.{ .anchor = 4, .head = 5 }}, 0);

    // The next keystroke lands after the last, at the end of the text too.
    tx.clear();
    try TextTransform.insert("y").apply(gpa, &doc, &own, &tx);
    try expectText(&doc, "0xy123xy456789xy");
    try expectSelections(own, &.{ .{ .anchor = 3, .head = 5 }, .{ .anchor = 10, .head = 8 }, .point(16) }, 2);

    // Invalid or empty text changes nothing.
    tx.clear();
    try std.testing.expectError(error.InvalidUtf8, TextTransform.insert("\xff").apply(gpa, &doc, &own, &tx));
    try TextTransform.insert("").apply(gpa, &doc, &own, &tx);
    try std.testing.expectEqual(0, tx.changes.items.len);
    try std.testing.expectEqual(6, doc.version);
}

test "delete_backward removes the character before every selection" {
    const gpa = std.testing.allocator;
    var tx: Transaction = .{};
    defer tx.deinit(gpa);

    // The cursor at the start deletes nothing. The cursor on 'd' deletes
    // 'c', which the cursor on 'c' was on, so the two merge on 'd'.
    var doc = try Document.init("abcdef", gpa);
    defer doc.deinit();
    var own = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 1 });
    defer own.deinit(gpa);
    try own.add(gpa, &doc, .{ .anchor = 2, .head = 3 });
    try own.add(gpa, &doc, .{ .anchor = 3, .head = 4 });
    try TextTransform.delete_backward.apply(gpa, &doc, &own, &tx);
    try expectText(&doc, "adef");
    try std.testing.expectEqual(2, tx.changes.items.len);
    try expectSelections(own, &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 1, .head = 2 } }, 1);

    // The cursor on 'd' deletes the last character of "bc", which keeps
    // the rest, 'b'; deleting 'a' before it then moves both left.
    tx.clear();
    var word = try Document.init("abcdef", gpa);
    defer word.deinit();
    var neighbours = try Selections.init(gpa, &word, .{ .anchor = 1, .head = 3 });
    defer neighbours.deinit(gpa);
    try neighbours.add(gpa, &word, .{ .anchor = 3, .head = 4 });
    try TextTransform.delete_backward.apply(gpa, &word, &neighbours, &tx);
    try expectText(&word, "bdef");
    try expectSelections(neighbours, &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 1, .head = 2 } }, 1);

    // When only the last edit could be made, the selection it didn't reach
    // still loses the character it deleted.
    tx.clear();
    var full = try Document.init("abcdef", gpa);
    defer full.deinit();
    full.version = std.math.maxInt(u64) - 1;
    var cut_short = try Selections.init(gpa, &full, .{ .anchor = 1, .head = 3 });
    defer cut_short.deinit(gpa);
    try cut_short.add(gpa, &full, .{ .anchor = 3, .head = 4 });
    try std.testing.expectError(error.VersionOverflow, TextTransform.delete_backward.apply(gpa, &full, &cut_short, &tx));
    try expectText(&full, "abdef");
    try std.testing.expectEqual(1, tx.changes.items.len);
    try expectSelections(cut_short, &.{ .{ .anchor = 1, .head = 2 }, .{ .anchor = 2, .head = 3 } }, 1);

    // At the end of the text the empty selection stays at the end.
    tx.clear();
    var tail = try Document.init("ab", gpa);
    defer tail.deinit();
    var at_end = try Selections.init(gpa, &tail, .point(2));
    defer at_end.deinit(gpa);
    try TextTransform.delete_backward.apply(gpa, &tail, &at_end, &tx);
    try expectText(&tail, "a");
    try expectSelections(at_end, &.{.point(1)}, 0);

    // An empty document has nothing to delete.
    tx.clear();
    var empty = try Document.init("", gpa);
    defer empty.deinit();
    var none = try Selections.init(gpa, &empty, .point(0));
    defer none.deinit(gpa);
    try TextTransform.delete_backward.apply(gpa, &empty, &none, &tx);
    try std.testing.expectEqual(0, tx.changes.items.len);
    try std.testing.expectEqual(0, empty.version);
}

test "replacing a selection's text selects the new text" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("one two three", gpa);
    defer doc.deinit();
    // "one" forward, and "two " backward touching a cursor on the 't' of
    // "three".
    var own = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 3 });
    defer own.deinit(gpa);
    try own.add(gpa, &doc, .{ .anchor = 8, .head = 9 });
    try own.add(gpa, &doc, .{ .anchor = 8, .head = 4 });
    try expectSelections(own, &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 8, .head = 4 }, .{ .anchor = 8, .head = 9 } }, 1);
    // Another user's cursors on the 'o' of "one", the 'w' and the 'h'.
    var other = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 1 });
    defer other.deinit(gpa);
    try other.add(gpa, &doc, .{ .anchor = 5, .head = 6 });
    try other.add(gpa, &doc, .{ .anchor = 9, .head = 10 });

    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try (TextTransform{ .address = .selection, .text = "12345" }).apply(gpa, &doc, &own, &tx);
    other.map(&doc, tx.changes.items);
    try expectText(&doc, "12345 1234512345hree");

    // Each covers its new text, keeps its direction, and stays apart from
    // the one it touches.
    try expectSelections(own, &.{ .{ .anchor = 0, .head = 5 }, .{ .anchor = 11, .head = 6 }, .{ .anchor = 11, .head = 16 } }, 1);
    // The cursors on replaced characters move to the start of what replaced
    // them; the one on 'h' stays on it.
    try expectSelections(other, &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 6, .head = 7 }, .{ .anchor = 16, .head = 17 } }, 2);
}

test "insert keeps what it typed when allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn typeEverywhere(alloc: Allocator) !void {
            // Cursors on 'A' to 'D', and another user's on 'a' to 'd' right
            // after them. The long text splits rope leaves as it goes in.
            const at = [_]usize{ 100, 900, 1700, 2500 };
            var text: [3000]u8 = @splat('.');
            for (at, "ABCD", "abcd") |offset, own_mark, other_mark| {
                text[offset] = own_mark;
                text[offset + 1] = other_mark;
            }
            var doc = try Document.init(&text, alloc);
            defer doc.deinit();
            var own = try Selections.init(alloc, &doc, .point(at[0]));
            defer own.deinit(alloc);
            var other = try Selections.init(alloc, &doc, .point(at[0] + 1));
            defer other.deinit(alloc);
            for (at[1..]) |offset| {
                try own.add(alloc, &doc, .point(offset));
                try other.add(alloc, &doc, .point(offset + 1));
            }
            var tx: Transaction = .{};
            defer tx.deinit(alloc);

            const typed: [600]u8 = @splat('x');
            const result = TextTransform.insert(&typed).apply(alloc, &doc, &own, &tx);
            other.map(&doc, tx.changes.items);

            // `tx` lists every edit made, and they went in before the
            // last selections. Both sets stay on their characters.
            try std.testing.expectEqual(@as(u64, tx.changes.items.len), doc.version);
            try std.testing.expectEqual(text.len + tx.changes.items.len * typed.len, doc.len());
            try std.testing.expectEqual(at.len, own.items.items.len);
            try std.testing.expectEqual(at.len, other.items.items.len);
            for (own.items.items, other.items.items, "ABCD", "abcd", 0..) |mine, theirs, own_mark, other_mark, index| {
                try std.testing.expectEqual(own_mark, doc.rope.byteAt(mine.range().start));
                try std.testing.expectEqual(other_mark, doc.rope.byteAt(theirs.range().start));
                const typed_here = index >= at.len - tx.changes.items.len;
                try std.testing.expectEqual(typed_here, doc.rope.byteAt(mine.range().start - 1) == 'x');
            }
            return result;
        }
    }.typeEverywhere, .{});
}
