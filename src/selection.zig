const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const ByteOffset = document.ByteOffset;
const Range = document.Range;
const Change = document.Change;

/// A selection between two byte offsets, each at a code-point boundary of
/// its document. `anchor` stays where the selection started and `head` moves;
/// an empty selection is a cursor between bytes.
pub const Selection = struct {
    anchor: ByteOffset,
    head: ByteOffset,

    pub fn cursor(offset: ByteOffset) Selection {
        return .{ .anchor = offset, .head = offset };
    }

    /// The selected bytes, whichever way the selection points.
    pub fn range(self: Selection) Range {
        return .{ .start = @min(self.anchor, self.head), .end = @max(self.anchor, self.head) };
    }

    pub fn isEmpty(self: Selection) bool {
        return self.anchor == self.head;
    }

    /// The selection after `change`, an edit it didn't make. A cursor stays
    /// before text inserted at it, and a non-empty selection doesn't grow
    /// from text inserted at its edges. Direction is kept.
    pub fn map(self: Selection, change: Change) Selection {
        if (self.isEmpty()) return cursor(mapOffset(self.head, change, .before));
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
};

/// Where an offset at an insertion point goes: before or after the text.
const Bias = enum { before, after };

/// Map `offset` through `change`, which `Document` makes either a pure
/// insertion or a pure deletion. An offset in deleted text, or at either end
/// of it, moves to the start of the deletion.
fn mapOffset(offset: ByteOffset, change: Change, bias: Bias) ByteOffset {
    std.debug.assert(change.old_end == change.start or change.new_end == change.start);
    if (offset < change.start) return offset;
    if (offset > change.old_end) return offset - change.old_end + change.new_end;
    // A deletion has `new_end == start`, so only an insertion point depends
    // on the bias.
    return switch (bias) {
        .before => change.start,
        .after => change.new_end,
    };
}

/// One or more selections over one document, sorted by start, none
/// overlapping. Selections that overlap merge, and so do selections that
/// touch when one of them is empty; two non-empty selections that touch stay
/// apart. Change it through `add` and `map` so this holds.
pub const Selections = struct {
    items: std.ArrayList(Selection),
    /// The index of the selection a view follows.
    primary: usize,

    pub fn init(gpa: Allocator, selection: Selection) Allocator.Error!Selections {
        var items: std.ArrayList(Selection) = .empty;
        try items.append(gpa, selection);
        return .{ .items = items, .primary = 0 };
    }

    pub fn deinit(self: *Selections, gpa: Allocator) void {
        self.items.deinit(gpa);
        self.* = undefined;
    }

    /// Add `selection` as the primary, merged with any selection it overlaps
    /// or touches by the rules above.
    pub fn add(self: *Selections, gpa: Allocator, selection: Selection) Allocator.Error!void {
        const start = selection.range().start;
        const at = for (self.items.items, 0..) |existing, index| {
            if (existing.range().start > start) break index;
        } else self.items.items.len;
        try self.items.insert(gpa, at, selection);
        self.primary = at;
        self.normalize();
    }

    /// Map every selection through `change`, an edit none of them made, and
    /// merge the ones it brings together.
    pub fn map(self: *Selections, change: Change) void {
        // Mapping keeps the order: offsets never pass each other, and where
        // two selections share an edge, the first is non-empty and its end
        // maps before any text inserted there.
        for (self.items.items) |*selection| selection.* = selection.map(change);
        self.normalize();
    }

    /// Merge runs of selections that overlap or touch. `items` must be sorted
    /// by start.
    fn normalize(self: *Selections) void {
        const items = self.items.items;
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

            // Direction comes from the primary if it is in the run and not
            // empty, else from the run's last non-empty selection.
            const has_primary = self.primary >= first and self.primary < next;
            var backward = false;
            if (has_primary and !items[self.primary].isEmpty()) {
                backward = items[self.primary].head < items[self.primary].anchor;
            } else {
                var index = next;
                while (index > first) {
                    index -= 1;
                    if (!items[index].isEmpty()) {
                        backward = items[index].head < items[index].anchor;
                        break;
                    }
                }
            }
            if (has_primary) primary = out;
            items[out] = if (backward) .{ .anchor = end, .head = start } else .{ .anchor = start, .head = end };
            out += 1;
            first = next;
        }
        self.items.shrinkRetainingCapacity(out);
        self.primary = primary;
    }
};

fn expectSelections(selections: Selections, expected: []const Selection, primary: usize) !void {
    try std.testing.expectEqualSlices(Selection, expected, selections.items.items);
    try std.testing.expectEqual(primary, selections.primary);
}

test "Selection maps offsets through deletions" {
    var doc = try Document.init("0123456789", std.testing.allocator);
    defer doc.deinit();
    const change = (try doc.delete(.{ .start = 3, .end = 6 })).?;

    // Before, inside, at the end of, and after the deleted bytes.
    try std.testing.expectEqual(Selection.cursor(2), Selection.cursor(2).map(change));
    try std.testing.expectEqual(Selection.cursor(3), Selection.cursor(4).map(change));
    try std.testing.expectEqual(Selection.cursor(3), Selection.cursor(6).map(change));
    try std.testing.expectEqual(Selection.cursor(5), Selection.cursor(8).map(change));
    // A selection the deletion covers becomes a cursor at its start.
    try std.testing.expectEqual(Selection.cursor(3), (Selection{ .anchor = 4, .head = 5 }).map(change));
}

test "Selection keeps text inserted at its edges outside" {
    var doc = try Document.init("0123456789", std.testing.allocator);
    defer doc.deinit();

    // "ab" at 4: a cursor there stays before it; a selection starting there
    // shifts with it, keeping its direction.
    const at_start = (try doc.insert(4, "ab")).?;
    try std.testing.expectEqual(Selection.cursor(4), Selection.cursor(4).map(at_start));
    try std.testing.expectEqual(Selection.cursor(7), Selection.cursor(5).map(at_start));
    try std.testing.expectEqual(Selection{ .anchor = 6, .head = 9 }, (Selection{ .anchor = 4, .head = 7 }).map(at_start));
    try std.testing.expectEqual(Selection{ .anchor = 9, .head = 6 }, (Selection{ .anchor = 7, .head = 4 }).map(at_start));

    // "cd" at 9, the end of [6, 9).
    const at_end = (try doc.insert(9, "cd")).?;
    try std.testing.expectEqual(Selection{ .anchor = 6, .head = 9 }, (Selection{ .anchor = 6, .head = 9 }).map(at_end));
    try std.testing.expectEqual(Selection{ .anchor = 9, .head = 6 }, (Selection{ .anchor = 9, .head = 6 }).map(at_end));
}

test "Selections merge what an edit brings together" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("0123456789abc", gpa);
    defer doc.deinit();

    // Deleting across two cursors leaves one.
    var cursors = try Selections.init(gpa, .cursor(2));
    defer cursors.deinit(gpa);
    try cursors.add(gpa, .cursor(5));
    cursors.map((try doc.delete(.{ .start = 1, .end = 6 })).?);
    try expectSelections(cursors, &.{.cursor(1)}, 0);

    // Text inserted between selections, or where two non-empty selections
    // touch, separates them.
    var touching = try Selections.init(gpa, .{ .anchor = 1, .head = 3 });
    defer touching.deinit(gpa);
    try touching.add(gpa, .{ .anchor = 3, .head = 5 });
    try expectSelections(touching, &.{ .{ .anchor = 1, .head = 3 }, .{ .anchor = 3, .head = 5 } }, 1);
    touching.map((try doc.insert(3, "xy")).?);
    try expectSelections(touching, &.{ .{ .anchor = 1, .head = 3 }, .{ .anchor = 5, .head = 7 } }, 1);

    // A deletion moves a cursor onto the end of a backward selection: it
    // merges into it and keeps its direction, and the primary after them
    // shifts down an index.
    var set = try Selections.init(gpa, .{ .anchor = 3, .head = 1 });
    defer set.deinit(gpa);
    try set.add(gpa, .cursor(6));
    try set.add(gpa, .cursor(8));
    try expectSelections(set, &.{ .{ .anchor = 3, .head = 1 }, .cursor(6), .cursor(8) }, 2);
    set.map((try doc.delete(.{ .start = 3, .end = 6 })).?);
    try expectSelections(set, &.{ .{ .anchor = 3, .head = 1 }, .cursor(5) }, 1);
}

test "Selections merge overlapping and touching selections when added" {
    const gpa = std.testing.allocator;

    var overlapping = try Selections.init(gpa, .{ .anchor = 1, .head = 4 });
    defer overlapping.deinit(gpa);
    try overlapping.add(gpa, .{ .anchor = 3, .head = 6 });
    try expectSelections(overlapping, &.{.{ .anchor = 1, .head = 6 }}, 0);
    // The primary sets the direction of what it merges into.
    try overlapping.add(gpa, .{ .anchor = 7, .head = 5 });
    try expectSelections(overlapping, &.{.{ .anchor = 7, .head = 1 }}, 0);

    var cursors = try Selections.init(gpa, .cursor(3));
    defer cursors.deinit(gpa);
    try cursors.add(gpa, .cursor(3));
    try expectSelections(cursors, &.{.cursor(3)}, 0);
    // A cursor touching either edge merges into the selection, which keeps
    // its direction and becomes the primary.
    try cursors.add(gpa, .{ .anchor = 5, .head = 3 });
    try expectSelections(cursors, &.{.{ .anchor = 5, .head = 3 }}, 0);
    try cursors.add(gpa, .cursor(0));
    try cursors.add(gpa, .cursor(5));
    try expectSelections(cursors, &.{ .cursor(0), .{ .anchor = 5, .head = 3 } }, 1);

    // Non-empty selections that only touch stay apart, in order.
    var touching = try Selections.init(gpa, .{ .anchor = 3, .head = 5 });
    defer touching.deinit(gpa);
    try touching.add(gpa, .{ .anchor = 0, .head = 3 });
    try expectSelections(touching, &.{ .{ .anchor = 0, .head = 3 }, .{ .anchor = 3, .head = 5 } }, 0);
}
