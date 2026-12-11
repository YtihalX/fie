const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const ByteOffset = document.ByteOffset;
const Range = document.Range;
const Change = document.Change;

/// A selection between two byte offsets, each at a code-point boundary of
/// its document. `anchor` stays where the selection started and `head` moves.
/// A cursor is a selection one character wide, drawn as a block on the
/// character `cursor` returns.
pub const Selection = struct {
    anchor: ByteOffset,
    head: ByteOffset,

    /// The empty selection at `offset`.
    pub fn point(offset: ByteOffset) Selection {
        return .{ .anchor = offset, .head = offset };
    }

    /// The selected bytes, whichever way the selection points.
    pub fn range(self: Selection) Range {
        return .{ .start = @min(self.anchor, self.head), .end = @max(self.anchor, self.head) };
    }

    pub fn isEmpty(self: Selection) bool {
        return self.anchor == self.head;
    }

    /// The offset of the character the block cursor covers: the one before
    /// `head` when the selection points forward, else the one at `head`.
    pub fn cursor(self: Selection, doc: *const Document) ByteOffset {
        return if (self.head > self.anchor) previousOf(doc, self.head) else self.head;
    }

    /// Put the block cursor on the character at `target`. Without `extend`
    /// the result is empty at `target`, and `Selections` widens it over that
    /// character. With `extend`, the result covers the anchor's character and
    /// the target's: when the head crosses the anchor, the anchor moves to the
    /// other side of its character.
    pub fn putCursor(self: Selection, doc: *const Document, target: ByteOffset, extend: bool) Selection {
        if (!extend) return point(target);
        var anchor = self.anchor;
        if (self.head >= self.anchor and target < self.anchor) {
            anchor = nextOf(doc, anchor);
        } else if (self.head < self.anchor and target >= self.anchor) {
            anchor = previousOf(doc, anchor);
        }
        if (anchor <= target) return .{ .anchor = anchor, .head = nextOf(doc, target) };
        return .{ .anchor = anchor, .head = target };
    }

    /// Move the block cursor by `motion`; see `putCursor` for `extend`.
    pub fn move(self: Selection, doc: *const Document, motion: Motion, extend: bool) Selection {
        // Selections hold valid offsets, so the document lookups can't fail.
        const from = self.cursor(doc);
        const target = switch (motion) {
            .left => |count| target: {
                var offset = from;
                for (0..count) |_| {
                    if (offset == 0) break;
                    offset = previousOf(doc, offset);
                }
                break :target offset;
            },
            .right => |count| target: {
                var offset = from;
                for (0..count) |_| {
                    if (offset == doc.len()) break;
                    offset = nextOf(doc, offset);
                }
                break :target offset;
            },
            .line_start => (doc.lineAt(from) catch unreachable).start,
            .line_end => target: {
                const line = doc.lineAt(from) catch unreachable;
                // On an empty line, the block covers the line break.
                break :target @max(line.start, previousOf(doc, line.end));
            },
            .first_non_blank => (doc.firstNonBlank(from) catch unreachable) orelse return self,
        };
        return self.putCursor(doc, target, extend);
    }

    /// The selection after `change`, an edit it didn't make. An offset in
    /// removed text moves to the start of what replaced it, and one at the
    /// end of removed text to the end of what replaced it. At a pure
    /// insertion point, an empty selection stays before the new text, and a
    /// non-empty one, such as a block cursor, doesn't grow from it, so a
    /// block cursor stays on its character. Direction is kept.
    pub fn map(self: Selection, change: Change) Selection {
        if (self.isEmpty()) return point(mapOffset(self.head, change, .before));
        // The start maps past text inserted at it and the end before it.
        if (self.anchor < self.head) return .{
            .anchor = mapOffset(self.anchor, change, .after),
            .head = mapOffset(self.head, change, .before),
        };
        return .{
            .anchor = mapOffset(self.anchor, change, .before),
            .head = mapOffset(self.head, change, .after),
        };
    }

    /// Widen an empty selection over the character after it. An empty
    /// selection at the end of the text has none and stays empty.
    fn minWidth1(self: Selection, doc: *const Document) Selection {
        if (!self.isEmpty()) return self;
        return .{ .anchor = self.head, .head = nextOf(doc, self.head) };
    }
};

/// Where a block cursor goes. `left` and `right` step over a count of
/// characters, across line breaks, and stop at the start and end of the
/// text. `line_end` goes to the line's last character, or to its line break
/// when the line is empty. `first_non_blank` skips spaces and tabs, and
/// leaves the selection alone on a blank line.
pub const Motion = union(enum) {
    left: usize,
    right: usize,
    line_start,
    line_end,
    first_non_blank,
};

fn nextOf(doc: *const Document, offset: ByteOffset) ByteOffset {
    return doc.nextBoundary(offset) catch unreachable;
}

fn previousOf(doc: *const Document, offset: ByteOffset) ByteOffset {
    return doc.previousBoundary(offset) catch unreachable;
}

/// Where an offset at an insertion point goes: before or after the text.
const Bias = enum { before, after };

/// Map `offset` through `change`. An offset before the change stays, and so
/// does one at the start of text it removes; one inside removed text moves
/// to the change's start, and one at or after its end shifts by the length
/// difference. At a pure insertion point, `bias` decides.
fn mapOffset(offset: ByteOffset, change: Change, bias: Bias) ByteOffset {
    if (offset < change.start) return offset;
    if (change.old_end == change.start and offset == change.start) return switch (bias) {
        .before => change.start,
        .after => change.new_end,
    };
    if (offset < change.old_end) return change.start;
    return offset - change.old_end + change.new_end;
}

/// One or more selections over one document, sorted by start, none
/// overlapping. Each is at least one character wide, except an empty
/// selection at the end of the text. Selections that overlap merge, and so do
/// selections that touch when one of them is empty; two non-empty selections
/// that touch stay apart. `add`, `map` and `move` widen empty selections
/// before merging, so this holds; a text transform that places its own
/// selections writes `items` directly, then calls `widenAndMerge`.
pub const Selections = struct {
    items: std.ArrayList(Selection),
    /// The index of the selection a view follows.
    primary: usize,

    pub fn init(gpa: Allocator, doc: *const Document, selection: Selection) Allocator.Error!Selections {
        var items: std.ArrayList(Selection) = .empty;
        try items.append(gpa, selection.minWidth1(doc));
        return .{ .items = items, .primary = 0 };
    }

    pub fn deinit(self: *Selections, gpa: Allocator) void {
        self.items.deinit(gpa);
        self.* = undefined;
    }

    /// Add `selection` as the primary, merged with any selection it overlaps
    /// or touches by the rules above.
    pub fn add(self: *Selections, gpa: Allocator, doc: *const Document, selection: Selection) Allocator.Error!void {
        const widened = selection.minWidth1(doc);
        const start = widened.range().start;
        const at = for (self.items.items, 0..) |existing, index| {
            if (existing.range().start > start) break index;
        } else self.items.items.len;
        try self.items.insert(gpa, at, widened);
        self.primary = at;
        self.normalize();
    }

    /// Map every selection through `changes`, edits none of them made, in
    /// the order they were made, then widen and merge once. `doc` must be
    /// the edited document; no changes leave the selections as they are.
    pub fn map(self: *Selections, doc: *const Document, changes: []const Change) void {
        if (changes.len == 0) return;
        for (changes[0 .. changes.len - 1], changes[1..]) |a, b| std.debug.assert(b.version == a.version + 1);
        std.debug.assert(doc.version == changes[changes.len - 1].version);
        mapSorted(self.items.items, changes);
        self.widenAndMerge(doc);
    }

    /// Move every selection by `motion` and merge the ones that meet.
    pub fn move(self: *Selections, doc: *const Document, motion: Motion, extend: bool) void {
        // Targets follow the order of the cursors, so starts stay in order.
        for (self.items.items) |*selection| selection.* = selection.move(doc, motion, extend);
        self.widenAndMerge(doc);
    }

    /// Widen empty selections, then merge, so the rules above hold again
    /// after `items` was written directly. `items` must be sorted by start;
    /// widening doesn't move starts.
    pub fn widenAndMerge(self: *Selections, doc: *const Document) void {
        for (self.items.items) |*selection| selection.* = selection.minWidth1(doc);
        self.normalize();
    }

    /// Merge runs of selections that overlap or touch. `items` must be sorted
    /// by start.
    fn normalize(self: *Selections) void {
        const items = self.items.items;
        if (std.debug.runtime_safety) {
            for (items[0 .. items.len - 1], items[1..]) |a, b| std.debug.assert(a.range().start <= b.range().start);
        }
        var out: usize = 0;
        var primary: usize = undefined;
        var first: usize = 0;
        while (first < items.len) {
            const start = items[first].range().start;
            var end = items[first].range().end;
            var next = first + 1;
            while (next < items.len) : (next += 1) {
                const r = items[next].range();
                const merges = r.start < end or
                    (r.start == end and (r.start == r.end or start == end));
                if (!merges) break;
                end = @max(end, r.end);
            }

            // As in Helix, a merged run points backward only when every
            // selection in it does; an empty selection counts as forward.
            const backward = for (items[first..next]) |selection| {
                if (selection.head >= selection.anchor) break false;
            } else true;
            if (self.primary >= first and self.primary < next) primary = out;
            items[out] = if (backward) .{ .anchor = end, .head = start } else .{ .anchor = start, .head = end };
            out += 1;
            first = next;
        }
        self.items.shrinkRetainingCapacity(out);
        self.primary = primary;
    }
};

/// Map `items`, sorted by start with none overlapping, through `changes` in
/// the order they were made, as mapping each selection through each change
/// would. Takes time linear in `items` and `changes` for every run of
/// changes made back to front, as a text transform makes them, or front to
/// back, as undoing one replays them; a change that starts a new run costs a
/// pass over `items`. Mapping keeps starts in order.
pub fn mapSorted(items: []Selection, changes: []const Change) void {
    var start: usize = 0;
    while (start < changes.len) {
        var end = start + 1;
        const backward = end == changes.len or isBackToFront(changes[start], changes[end]);
        while (end < changes.len and (if (backward)
            isBackToFront(changes[end - 1], changes[end])
        else
            isFrontToBack(changes[end - 1], changes[end]))) end += 1;
        if (backward) mapBackToFront(items, changes[start..end]) else mapFrontToBack(items, changes[start..end]);
        start = end;
    }
}

/// Whether `b`, made after `a`, lies at or before `a`'s start, so both are in
/// the same coordinates.
fn isBackToFront(a: Change, b: Change) bool {
    return b.old_end <= a.start;
}

/// Whether `b`, made after `a`, lies at or after the end of what `a` made.
fn isFrontToBack(a: Change, b: Change) bool {
    return b.start >= a.new_end;
}

fn lengthDifference(change: Change) usize {
    // Wrapping: offsets plus the sum of these differences are offsets again.
    return change.new_end -% change.old_end;
}

fn shifted(selection: Selection, by: usize) Selection {
    return .{ .anchor = selection.anchor +% by, .head = selection.head +% by };
}

/// Map through `run`, made back to front: every change is in the original
/// coordinates, and lies at or before the start of the one made before it.
/// For each selection, changes after it don't move it, and changes that
/// overlap it are mapped one by one; every change before it shifts it by its
/// length difference, except that an empty selection at the end of the
/// change just before it stays before text a pure insertion puts there, and
/// then moves on through the changes touching it from the front.
fn mapBackToFront(items: []Selection, run: []const Change) void {
    // `before` changes, from the front, lie at or before the current
    // selection's start; `shift` sums their length differences.
    var before: usize = 0;
    var shift: usize = 0;
    // Where an empty selection at the end of the last of them ends up.
    var at_end: ByteOffset = 0;
    for (items) |*selection| {
        const range = selection.range();
        while (before < run.len) : (before += 1) {
            const change = run[run.len - 1 - before];
            if (change.old_end > range.start) break;
            // Text that replaced removed text puts it after the new text,
            // past every change before. A pure insertion keeps it at the
            // start and a pure deletion moves it there, where a change
            // ending at that start takes it on.
            at_end = if (change.old_end > change.start and change.new_end > change.start)
                change.new_end +% shift
            else if (before > 0 and run[run.len - before].old_end == change.start)
                at_end
            else
                change.start +% shift;
            shift +%= lengthDifference(change);
        }
        var overlapping = before;
        while (overlapping < run.len and run[run.len - 1 - overlapping].start < range.end) overlapping += 1;
        var mapped = selection.*;
        for (run[run.len - overlapping .. run.len - before]) |change| mapped = mapped.map(change);
        selection.* = if (mapped.isEmpty() and before > 0 and run[run.len - before].old_end == mapped.head)
            .point(at_end)
        else
            shifted(mapped, shift);
    }
}

/// Map through `run`, made front to back: every change lies at or after the
/// end of what the one before it made, in the coordinates it left.
/// Changes that end before a selection shift it, changes that overlap it are
/// mapped one by one, and changes after it don't move it.
fn mapFrontToBack(items: []Selection, run: []const Change) void {
    // Changes before `next` end before the current selection; `shift` sums
    // their length differences.
    var next: usize = 0;
    var shift: usize = 0;
    for (items) |*selection| {
        var mapped = shifted(selection.*, shift);
        while (next < run.len and run[next].old_end < mapped.range().start) : (next += 1) {
            const by = lengthDifference(run[next]);
            shift +%= by;
            mapped = shifted(mapped, by);
        }
        for (run[next..]) |change| {
            if (change.start >= mapped.range().end) break;
            mapped = mapped.map(change);
        }
        selection.* = mapped;
    }
}

fn expectSelections(selections: Selections, expected: []const Selection, primary: usize) !void {
    try std.testing.expectEqualSlices(Selection, expected, selections.items.items);
    try std.testing.expectEqual(primary, selections.primary);
}

/// Start one selection at `start` in `doc`, apply `motion`, and compare.
fn expectMove(doc: *const Document, start: Selection, motion: Motion, extend: bool, expected: Selection) !void {
    var selections = try Selections.init(std.testing.allocator, doc, start);
    defer selections.deinit(std.testing.allocator);
    selections.move(doc, motion, extend);
    try expectSelections(selections, &.{expected}, 0);
}

test "Selection maps offsets through deletions" {
    var doc = try Document.init("0123456789", std.testing.allocator);
    defer doc.deinit();
    const change = (try doc.delete(.{ .start = 3, .end = 6 })).?;

    // Before, inside, at the end of, and after the deleted bytes.
    try std.testing.expectEqual(Selection.point(2), Selection.point(2).map(change));
    try std.testing.expectEqual(Selection.point(3), Selection.point(4).map(change));
    try std.testing.expectEqual(Selection.point(3), Selection.point(6).map(change));
    try std.testing.expectEqual(Selection.point(5), Selection.point(8).map(change));
    // A selection the deletion covers becomes empty at its start.
    try std.testing.expectEqual(Selection.point(3), (Selection{ .anchor = 4, .head = 5 }).map(change));
}

test "Selection keeps text inserted at its edges outside" {
    var doc = try Document.init("0123456789", std.testing.allocator);
    defer doc.deinit();

    // "ab" at 4: an empty selection there stays before it; a selection
    // starting there shifts with it, keeping its direction.
    const at_start = (try doc.insert(4, "ab")).?;
    try std.testing.expectEqual(Selection.point(4), Selection.point(4).map(at_start));
    try std.testing.expectEqual(Selection.point(7), Selection.point(5).map(at_start));
    try std.testing.expectEqual(Selection{ .anchor = 6, .head = 9 }, (Selection{ .anchor = 4, .head = 7 }).map(at_start));
    try std.testing.expectEqual(Selection{ .anchor = 9, .head = 6 }, (Selection{ .anchor = 7, .head = 4 }).map(at_start));

    // "cd" at 9, the end of [6, 9).
    const at_end = (try doc.insert(9, "cd")).?;
    try std.testing.expectEqual(Selection{ .anchor = 6, .head = 9 }, (Selection{ .anchor = 6, .head = 9 }).map(at_end));
    try std.testing.expectEqual(Selection{ .anchor = 9, .head = 6 }, (Selection{ .anchor = 9, .head = 6 }).map(at_end));
}

test "Selection maps offsets through a replacement" {
    var doc = try Document.init("0123456789", std.testing.allocator);
    defer doc.deinit();
    // "345" becomes "abcde".
    const change = (try doc.replace(.{ .start = 3, .end = 6 }, "abcde")).?;

    // Before, at the start of, inside, at the end of, and after the
    // replaced bytes.
    try std.testing.expectEqual(Selection.point(2), Selection.point(2).map(change));
    try std.testing.expectEqual(Selection.point(3), Selection.point(3).map(change));
    try std.testing.expectEqual(Selection.point(3), Selection.point(4).map(change));
    try std.testing.expectEqual(Selection.point(8), Selection.point(6).map(change));
    try std.testing.expectEqual(Selection.point(10), Selection.point(8).map(change));
    // Selections ending where it starts, or starting where it ends, stay
    // outside the new text, in either direction.
    try std.testing.expectEqual(Selection{ .anchor = 1, .head = 3 }, (Selection{ .anchor = 1, .head = 3 }).map(change));
    try std.testing.expectEqual(Selection{ .anchor = 3, .head = 1 }, (Selection{ .anchor = 3, .head = 1 }).map(change));
    try std.testing.expectEqual(Selection{ .anchor = 8, .head = 11 }, (Selection{ .anchor = 6, .head = 9 }).map(change));
    try std.testing.expectEqual(Selection{ .anchor = 11, .head = 8 }, (Selection{ .anchor = 9, .head = 6 }).map(change));
    // The replaced selection covers the new text.
    try std.testing.expectEqual(Selection{ .anchor = 3, .head = 8 }, (Selection{ .anchor = 3, .head = 6 }).map(change));
    try std.testing.expectEqual(Selection{ .anchor = 8, .head = 3 }, (Selection{ .anchor = 6, .head = 3 }).map(change));
}

test "Selection extends keeping the anchor's character selected" {
    var doc = try Document.init("abcdef", std.testing.allocator);
    defer doc.deinit();
    const on_e: Selection = .{ .anchor = 4, .head = 5 };

    // Crossing the anchor moves it over `e`, so `de` is selected backward.
    try std.testing.expectEqual(Selection{ .anchor = 5, .head = 3 }, on_e.putCursor(&doc, 3, true));
    try std.testing.expectEqual(Selection{ .anchor = 4, .head = 6 }, on_e.putCursor(&doc, 5, true));
    // Crossing back moves the anchor back, so `ef` is selected forward.
    try std.testing.expectEqual(Selection{ .anchor = 4, .head = 6 }, (Selection{ .anchor = 5, .head = 3 }).putCursor(&doc, 5, true));
    // Without extending, the cursor leaves the anchor behind.
    try std.testing.expectEqual(Selection.point(3), on_e.putCursor(&doc, 3, false));
}

test "Selections move by characters across line breaks" {
    // Bytes: 'a' at 0, 'b' at 1, LF at 2, 'c' at 3, 'd' at 4, EOF at 5.
    var doc = try Document.init("ab\ncd", std.testing.allocator);
    defer doc.deinit();
    const on_b: Selection = .{ .anchor = 1, .head = 2 };

    // The LF is one character to step over.
    try expectMove(&doc, on_b, .{ .right = 1 }, false, .{ .anchor = 2, .head = 3 });
    try expectMove(&doc, on_b, .{ .right = 2 }, false, .{ .anchor = 3, .head = 4 });
    try expectMove(&doc, .{ .anchor = 3, .head = 4 }, .{ .left = 2 }, false, on_b);
    // Counts stop at the start, and at the end, where no character is left
    // to cover.
    try expectMove(&doc, on_b, .{ .left = 9 }, false, .{ .anchor = 0, .head = 1 });
    try expectMove(&doc, on_b, .{ .right = 9 }, false, .point(5));
    try expectMove(&doc, .point(5), .{ .left = 1 }, false, .{ .anchor = 4, .head = 5 });
    // Extending from `b` over two characters covers "b\nc".
    try expectMove(&doc, on_b, .{ .right = 2 }, true, .{ .anchor = 1, .head = 4 });
}

test "Selections move within a line" {
    // Rows: "  ab" at 0-3 with LF at 4, an empty row with LF at 5, "\tcd" at
    // 6-8 with "\r\n" at 9-10, and "   " at 11-13 without a line break.
    var doc = try Document.init("  ab\n\n\tcd\r\n   ", std.testing.allocator);
    defer doc.deinit();

    const on_b: Selection = .{ .anchor = 3, .head = 4 };
    try expectMove(&doc, on_b, .line_start, false, .{ .anchor = 0, .head = 1 });
    try expectMove(&doc, on_b, .first_non_blank, false, .{ .anchor = 2, .head = 3 });
    try expectMove(&doc, .{ .anchor = 2, .head = 3 }, .line_end, false, on_b);
    try expectMove(&doc, .{ .anchor = 2, .head = 3 }, .line_end, true, .{ .anchor = 2, .head = 4 });

    // On an empty line every motion lands on its line break.
    const on_empty: Selection = .{ .anchor = 5, .head = 6 };
    try expectMove(&doc, on_empty, .line_start, false, on_empty);
    try expectMove(&doc, on_empty, .line_end, false, on_empty);
    try expectMove(&doc, on_empty, .first_non_blank, false, on_empty);

    // `line_end` lands on the '\r', an ordinary character, and
    // `first_non_blank` skips the tab.
    const on_c: Selection = .{ .anchor = 7, .head = 8 };
    try expectMove(&doc, on_c, .line_end, false, .{ .anchor = 9, .head = 10 });
    try expectMove(&doc, on_c, .first_non_blank, false, on_c);
    try expectMove(&doc, on_c, .line_start, false, .{ .anchor = 6, .head = 7 });

    // A blank line keeps its selection on `first_non_blank`.
    try expectMove(&doc, .{ .anchor = 12, .head = 13 }, .first_non_blank, false, .{ .anchor = 12, .head = 13 });
    try expectMove(&doc, .{ .anchor = 12, .head = 13 }, .line_end, false, .{ .anchor = 13, .head = 14 });
}

test "Selections merge what a motion brings together" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("abc\ndef", gpa);
    defer doc.deinit();

    // Block cursors on neighbouring characters stay apart until a motion
    // puts them on the same one.
    var cursors = try Selections.init(gpa, &doc, .point(1));
    defer cursors.deinit(gpa);
    try cursors.add(gpa, &doc, .point(2));
    try cursors.add(gpa, &doc, .point(5));
    try expectSelections(cursors, &.{ .{ .anchor = 1, .head = 2 }, .{ .anchor = 2, .head = 3 }, .{ .anchor = 5, .head = 6 } }, 2);
    cursors.move(&doc, .line_start, false);
    try expectSelections(cursors, &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 4, .head = 5 } }, 1);
}

test "Selections keep every selection a character wide" {
    const gpa = std.testing.allocator;

    var empty = try Document.init("", gpa);
    defer empty.deinit();
    var at_end = try Selections.init(gpa, &empty, .point(0));
    defer at_end.deinit(gpa);
    try expectSelections(at_end, &.{.point(0)}, 0);

    var doc = try Document.init("0123456789", gpa);
    defer doc.deinit();
    var set = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 3 });
    defer set.deinit(gpa);
    try set.add(gpa, &doc, .point(5));
    try expectSelections(set, &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 5, .head = 6 } }, 1);

    // The deletion collapses the cursor onto the selection's end. It widens
    // over the next character before merging, so it stays a cursor.
    set.map(&doc, &.{(try doc.delete(.{ .start = 3, .end = 6 })).?});
    try expectSelections(set, &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 3, .head = 4 } }, 1);

    // Deleting all the text leaves one empty selection at its end.
    set.map(&doc, &.{(try doc.delete(.{ .start = 0, .end = doc.len() })).?});
    try expectSelections(set, &.{.point(0)}, 0);
}

test "Selections merge what an edit brings together" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("0123456789abc", gpa);
    defer doc.deinit();

    // Deleting across two cursors leaves one.
    var cursors = try Selections.init(gpa, &doc, .point(2));
    defer cursors.deinit(gpa);
    try cursors.add(gpa, &doc, .point(5));
    cursors.map(&doc, &.{(try doc.delete(.{ .start = 1, .end = 6 })).?});
    try expectSelections(cursors, &.{.{ .anchor = 1, .head = 2 }}, 0);

    // Text inserted between selections, or where two non-empty selections
    // touch, separates them.
    var touching = try Selections.init(gpa, &doc, .{ .anchor = 1, .head = 3 });
    defer touching.deinit(gpa);
    try touching.add(gpa, &doc, .{ .anchor = 3, .head = 5 });
    try expectSelections(touching, &.{ .{ .anchor = 1, .head = 3 }, .{ .anchor = 3, .head = 5 } }, 1);
    touching.map(&doc, &.{(try doc.insert(3, "xy")).?});
    try expectSelections(touching, &.{ .{ .anchor = 1, .head = 3 }, .{ .anchor = 5, .head = 7 } }, 1);

    // A deletion collapses a cursor onto the start of a backward selection.
    // The widened cursor points forward, so the two merge forward, and the
    // primary after them shifts down an index.
    var other = try Document.init("0123456789abc", gpa);
    defer other.deinit();
    var set = try Selections.init(gpa, &other, .point(5));
    defer set.deinit(gpa);
    try set.add(gpa, &other, .{ .anchor = 9, .head = 6 });
    try set.add(gpa, &other, .point(12));
    try expectSelections(set, &.{ .{ .anchor = 5, .head = 6 }, .{ .anchor = 9, .head = 6 }, .{ .anchor = 12, .head = 13 } }, 2);
    set.map(&other, &.{(try other.delete(.{ .start = 3, .end = 6 })).?});
    try expectSelections(set, &.{ .{ .anchor = 3, .head = 6 }, .{ .anchor = 9, .head = 10 } }, 1);
}

test "Selections merge overlapping selections when added" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("0123456789", gpa);
    defer doc.deinit();

    var overlapping = try Selections.init(gpa, &doc, .{ .anchor = 1, .head = 4 });
    defer overlapping.deinit(gpa);
    try overlapping.add(gpa, &doc, .{ .anchor = 3, .head = 6 });
    try expectSelections(overlapping, &.{.{ .anchor = 1, .head = 6 }}, 0);
    // A backward selection merging into a forward one points forward.
    try overlapping.add(gpa, &doc, .{ .anchor = 7, .head = 5 });
    try expectSelections(overlapping, &.{.{ .anchor = 1, .head = 7 }}, 0);

    // Backward selections merge backward, but a cursor added inside one
    // makes it forward.
    var backward = try Selections.init(gpa, &doc, .{ .anchor = 4, .head = 1 });
    defer backward.deinit(gpa);
    try backward.add(gpa, &doc, .{ .anchor = 6, .head = 3 });
    try expectSelections(backward, &.{.{ .anchor = 6, .head = 1 }}, 0);
    try backward.add(gpa, &doc, .point(2));
    try expectSelections(backward, &.{.{ .anchor = 1, .head = 6 }}, 0);

    // Two cursors on one character merge.
    var cursors = try Selections.init(gpa, &doc, .point(3));
    defer cursors.deinit(gpa);
    try cursors.add(gpa, &doc, .point(3));
    try expectSelections(cursors, &.{.{ .anchor = 3, .head = 4 }}, 0);

    // Non-empty selections that only touch stay apart, in order.
    var touching = try Selections.init(gpa, &doc, .{ .anchor = 3, .head = 5 });
    defer touching.deinit(gpa);
    try touching.add(gpa, &doc, .{ .anchor = 0, .head = 3 });
    try expectSelections(touching, &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 3, .head = 5 } }, 0);
}
