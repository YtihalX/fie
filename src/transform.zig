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
    /// Select the whole lines each selection touches, with `count` lines
    /// added; see `Selection.selectLines`.
    select_lines: usize,
    /// Each selection becomes a cursor on its block cursor's character.
    collapse,
    /// Each selection swaps its anchor and head.
    flip,
    /// One selection over the whole text.
    select_all,

    pub fn apply(self: SelectionTransform, doc: *const Document, selections: *Selections) void {
        const items = selections.items.items;
        switch (self) {
            .move => |move| return selections.move(doc, move.motion, move.extend),
            // Line starts and block cursors keep the order of starts.
            .select_lines => |count| for (items) |*sel| {
                sel.* = sel.selectLines(doc, count);
            },
            .collapse => for (items) |*sel| {
                sel.* = .point(sel.cursor(doc));
            },
            .flip => for (items) |*sel| {
                sel.* = sel.flip();
            },
            .select_all => {
                items[0] = .{ .anchor = 0, .head = doc.len() };
                selections.items.shrinkRetainingCapacity(1);
                selections.primary = 0;
            },
        }
        selections.widenAndMerge(doc);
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

        // Selections from `next` on are placed, less `shift`, the wrapping
        // sum of the length differences of the edits so far. The edits made
        // after a selection's own lie before it and only shift it, so adding
        // the final sum places it. The selections before `next` are as they
        // were: every edit so far lies at or after their addresses, which
        // therefore still hold. Time is linear in selections and edits.
        var next = items.len;
        var shift: usize = 0;
        defer {
            for (items[next..]) |*sel| sel.* = .{ .anchor = sel.anchor +% shift, .head = sel.head +% shift };
            // A selection the edits didn't reach follows them all, as
            // anyone else's selection would.
            selection.mapSorted(items[0..next], tx.changes.items[first..]);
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
                error.InvalidUtf8, error.InvalidRange => unreachable,
                else => |e| return e,
            };
            // Of the edits made before, the ones that start in the
            // selection move it; they are the last ones made.
            var placed = own;
            var earlier = made;
            while (earlier > first and tx.changes.items[earlier - 1].start < own.range().end) earlier -= 1;
            for (tx.changes.items[earlier..made]) |change| placed = placed.map(change);
            if (tx.changes.items.len > made) placed = .{
                .anchor = keep(placed.anchor, range, self.text.len),
                .head = keep(placed.head, range, self.text.len),
            };
            // A placed selection starts at or after `range.start`, where
            // every later edit ends, and maps past text inserted at its
            // start; an empty one lies past it unless no text is inserted.
            // So later edits only shift it.
            std.debug.assert(!placed.isEmpty() or placed.head > range.start or self.text.len == 0);
            for (tx.changes.items[made..]) |change| shift +%= change.new_end -% change.old_end;
            items[next - 1] = .{ .anchor = placed.anchor -% shift, .head = placed.head -% shift };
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
    // Another user's selections that were "one" and that ended where "two "
    // ended.
    var ending = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 3 });
    defer ending.deinit(gpa);
    try ending.add(gpa, &doc, .{ .anchor = 6, .head = 8 });

    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try (TextTransform{ .address = .selection, .text = "12345" }).apply(gpa, &doc, &own, &tx);
    other.map(&doc, tx.changes.items);
    ending.map(&doc, tx.changes.items);
    try expectText(&doc, "12345 1234512345hree");

    // Each covers its new text, keeps its direction, and stays apart from
    // the one it touches.
    try expectSelections(own, &.{ .{ .anchor = 0, .head = 5 }, .{ .anchor = 11, .head = 6 }, .{ .anchor = 11, .head = 16 } }, 1);
    // The cursors on replaced characters move to the start of what replaced
    // them; the one on 'h' stays on it.
    try expectSelections(other, &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 6, .head = 7 }, .{ .anchor = 16, .head = 17 } }, 2);
    // An end at the end of replaced text goes to the end of what replaced
    // it, so both now end after the new text.
    try expectSelections(ending, &.{ .{ .anchor = 0, .head = 5 }, .{ .anchor = 6, .head = 11 } }, 1);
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

/// `apply` as first written, which maps every placed selection through
/// every later edit and so takes time quadratic in selections. Tests check
/// `apply` against it.
fn applyReference(self: TextTransform, gpa: Allocator, doc: *Document, selections: *Selections, tx: *Transaction) !void {
    const items = selections.items.items;
    const first = tx.changes.items.len;
    var next = items.len;
    defer {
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
            error.InvalidUtf8, error.InvalidRange => unreachable,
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

/// Mapping every selection through every change, which `mapSorted` must
/// agree with.
fn mapReference(items: []Selection, changes: []const document.Change) void {
    for (items) |*sel| {
        for (changes) |change| sel.* = sel.map(change);
    }
}

/// Code-point boundaries of `doc`'s text, its end included.
fn boundaries(gpa: Allocator, doc: *const Document) !std.ArrayList(ByteOffset) {
    var list: std.ArrayList(ByteOffset) = .empty;
    errdefer list.deinit(gpa);
    var offset: ByteOffset = 0;
    try list.append(gpa, 0);
    while (offset < doc.len()) {
        offset = try doc.nextBoundary(offset);
        try list.append(gpa, offset);
    }
    return list;
}

/// Random selections over a document whose code-point boundaries are
/// `bounds`: some anywhere, some a run of touching one-character
/// selections, in either direction.
fn randomSelections(gpa: Allocator, random: std.Random, doc: *const Document, bounds: []const ByteOffset) !Selections {
    const pick = struct {
        fn of(r: std.Random, b: []const ByteOffset) ByteOffset {
            return b[r.uintLessThan(usize, b.len)];
        }
    }.of;
    var sels = try Selections.init(gpa, doc, .{ .anchor = pick(random, bounds), .head = pick(random, bounds) });
    errdefer sels.deinit(gpa);
    for (0..random.uintLessThan(usize, 4)) |_| {
        try sels.add(gpa, doc, .{ .anchor = pick(random, bounds), .head = pick(random, bounds) });
    }
    if (bounds.len > 1 and random.boolean()) {
        const from = random.uintLessThan(usize, bounds.len - 1);
        const to = from + 1 + random.uintLessThan(usize, bounds.len - 1 - from);
        const backward = random.boolean();
        for (from..to) |index| {
            const a = bounds[index];
            const b = bounds[index + 1];
            try sels.add(gpa, doc, if (backward) .{ .anchor = b, .head = a } else .{ .anchor = a, .head = b });
        }
    }
    return sels;
}

fn cloneSelections(gpa: Allocator, sels: *const Selections) !Selections {
    return .{ .items = try sels.items.clone(gpa), .primary = sels.primary };
}

/// Map copies of `sels` through `changes` with `mapSorted` and with the
/// reference, and fail unless both agree, before and after merging.
fn expectMapsAlike(gpa: Allocator, doc: *const Document, sels: *Selections, changes: []const document.Change) !void {
    var reference = try cloneSelections(gpa, sels);
    defer reference.deinit(gpa);
    selection.mapSorted(sels.items.items, changes);
    mapReference(reference.items.items, changes);
    try std.testing.expectEqualSlices(Selection, reference.items.items, sels.items.items);
    sels.widenAndMerge(doc);
}

fn expectSameText(a: *const Document, b: *const Document) !void {
    const gpa = std.testing.allocator;
    const left = try a.slice(.{ .start = 0, .end = a.len() }, gpa);
    defer gpa.free(left);
    const right = try b.slice(.{ .start = 0, .end = b.len() }, gpa);
    defer gpa.free(right);
    try std.testing.expectEqualStrings(right, left);
}

test "apply and mapping agree with mapping through every edit" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0xf1e);
    const random = prng.random();
    const pieces = [_][]const u8{ "a", "b", "é", "\n", "😀" };
    const texts = [_][]const u8{ "", "X", "YZ", "é" };
    for (0..4000) |_| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (0..random.uintLessThan(usize, 12)) |_| try text.appendSlice(gpa, pieces[random.uintLessThan(usize, pieces.len)]);

        // Both documents fail at the same allocation, if any; resizing in
        // place always fails, so both allocate alike.
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .resize_fail_index = 0 });
        var ref_failing: std.testing.FailingAllocator = .init(gpa, .{ .resize_fail_index = 0 });
        var doc = try Document.init(text.items, failing.allocator());
        defer doc.deinit();
        var ref_doc = try Document.init(text.items, ref_failing.allocator());
        defer ref_doc.deinit();
        var bounds = try boundaries(gpa, &doc);
        defer bounds.deinit(gpa);

        var own = try randomSelections(gpa, random, &doc, bounds.items);
        defer own.deinit(gpa);
        var ref_own = try cloneSelections(gpa, &own);
        defer ref_own.deinit(gpa);
        var other = try randomSelections(gpa, random, &doc, bounds.items);
        defer other.deinit(gpa);

        var tx: Transaction = .{};
        defer tx.deinit(failing.allocator());
        var ref_tx: Transaction = .{};
        defer ref_tx.deinit(ref_failing.allocator());
        // Mapped through both transforms' edits in one call.
        var both = try cloneSelections(gpa, &other);
        defer both.deinit(gpa);

        // Two text transforms, the first sometimes failing partway.
        for (0..2) |round| {
            const text_transform: TextTransform = .{
                .address = random.enumValue(TextTransform.Address),
                .text = texts[random.uintLessThan(usize, texts.len)],
            };
            if (round == 0 and random.uintLessThan(usize, 4) == 0) {
                const fail_after = random.uintLessThan(usize, 6);
                failing.fail_index = failing.alloc_index + fail_after;
                ref_failing.fail_index = ref_failing.alloc_index + fail_after;
            }
            const made = tx.changes.items.len;
            const result = text_transform.apply(failing.allocator(), &doc, &own, &tx);
            const ref_result = applyReference(text_transform, ref_failing.allocator(), &ref_doc, &ref_own, &ref_tx);
            failing.fail_index = std.math.maxInt(usize);
            ref_failing.fail_index = std.math.maxInt(usize);
            try std.testing.expectEqual(ref_result, result);
            try expectSameText(&doc, &ref_doc);
            try std.testing.expectEqualSlices(document.Change, ref_tx.changes.items, tx.changes.items);
            try std.testing.expectEqualSlices(Selection, ref_own.items.items, own.items.items);
            try std.testing.expectEqual(ref_own.primary, own.primary);

            try expectMapsAlike(gpa, &doc, &other, tx.changes.items[made..]);
        }
        try expectMapsAlike(gpa, &doc, &both, tx.changes.items);

        // Undo the edits, newest first, then redo them, then undo them
        // again: runs made front to back and back to front, one call each
        // and all in one call.
        var history = try cloneSelections(gpa, &other);
        defer history.deinit(gpa);
        var replayed: Transaction = .{};
        defer replayed.deinit(gpa);
        try tx.undo(gpa, &doc, &replayed);
        try expectMapsAlike(gpa, &doc, &other, replayed.changes.items);
        const undone = replayed.changes.items.len;
        try tx.redo(gpa, &doc, &replayed);
        try expectMapsAlike(gpa, &doc, &other, replayed.changes.items[undone..]);
        const redone = replayed.changes.items.len;
        try tx.undo(gpa, &doc, &replayed);
        try expectMapsAlike(gpa, &doc, &other, replayed.changes.items[redone..]);
        try expectMapsAlike(gpa, &doc, &history, replayed.changes.items);
    }
}

test "selection transforms collapse, flip and select lines" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("ab\ncd\nef", gpa);
    defer doc.deinit();
    var sels = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 2 });
    defer sels.deinit(gpa);
    try sels.add(gpa, &doc, .{ .anchor = 7, .head = 4 });

    // Each becomes a cursor on its block cursor's character.
    (SelectionTransform{ .collapse = {} }).apply(&doc, &sels);
    try expectSelections(sels, &.{ .{ .anchor = 1, .head = 2 }, .{ .anchor = 4, .head = 5 } }, 1);
    (SelectionTransform{ .flip = {} }).apply(&doc, &sels);
    try expectSelections(sels, &.{ .{ .anchor = 2, .head = 1 }, .{ .anchor = 5, .head = 4 } }, 1);
    // Whole lines, forward; touching lines stay apart until they overlap.
    (SelectionTransform{ .select_lines = 1 }).apply(&doc, &sels);
    try expectSelections(sels, &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 3, .head = 6 } }, 1);
    (SelectionTransform{ .select_lines = 1 }).apply(&doc, &sels);
    try expectSelections(sels, &.{.{ .anchor = 0, .head = 8 }}, 0);
}

test "selecting everything leaves one selection" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("ab\ncd", gpa);
    defer doc.deinit();
    var sels = try Selections.init(gpa, &doc, .{ .anchor = 1, .head = 2 });
    defer sels.deinit(gpa);
    try sels.add(gpa, &doc, .{ .anchor = 4, .head = 3 });
    (SelectionTransform{ .select_all = {} }).apply(&doc, &sels);
    try expectSelections(sels, &.{.{ .anchor = 0, .head = 5 }}, 0);

    var empty = try Document.init("", gpa);
    defer empty.deinit();
    var at_end = try Selections.init(gpa, &empty, .point(0));
    defer at_end.deinit(gpa);
    (SelectionTransform{ .select_all = {} }).apply(&empty, &at_end);
    try expectSelections(at_end, &.{.point(0)}, 0);
}
