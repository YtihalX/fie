const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const Range = document.Range;
const Change = document.Change;
const selection = @import("selection.zig");
const Selection = selection.Selection;
const Selections = selection.Selections;

// Every command edits the document at each selection, from the last to the
// first: an edit only shifts text after it, so each edit can use its
// selection's offsets as they were. A command appends one `Change` per edit
// to `changes`, in the order made, and places its own selections; the caller
// passes the changes on to everything else that follows the document. If an
// edit fails, the edits already made stay: `changes` lists them, the
// selections are placed for them, and the error is returned.

/// Delete the text of every selection. Each becomes a cursor on the
/// character after its text; an empty selection deletes nothing.
pub fn delete(gpa: Allocator, doc: *Document, selections: *Selections, changes: *std.ArrayList(Change)) !void {
    try deleteEach(gpa, doc, selections, changes, selected);
}

/// Delete the character before every selection, as backspace does. Each
/// selection stays on its own text; one at the start of the text deletes
/// nothing.
pub fn deleteBackward(gpa: Allocator, doc: *Document, selections: *Selections, changes: *std.ArrayList(Change)) !void {
    try deleteEach(gpa, doc, selections, changes, characterBefore);
}

/// Insert `text`, which must be valid UTF-8, before every selection, as
/// typing does. Each selection stays on its own text, after what was typed,
/// so the next keystroke lands after this one.
pub fn insert(
    gpa: Allocator,
    doc: *Document,
    selections: *Selections,
    text: []const u8,
    changes: *std.ArrayList(Change),
) !void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    if (text.len == 0) return;
    const items = selections.items.items;
    try changes.ensureUnusedCapacity(gpa, items.len);

    // Selections from `typed` on have `text` before them. Shifting each past
    // the copies typed before it keeps them sorted and apart, and an empty
    // selection at the end of the text stays at the end, where mapping would
    // leave it before the text and turn "xy" into "yx".
    var typed = items.len;
    defer for (items[typed..], 1..) |*moved, copies| {
        moved.anchor += copies * text.len;
        moved.head += copies * text.len;
    };
    while (typed > 0) {
        const change = doc.insert(items[typed - 1].range().start, text) catch |err| switch (err) {
            error.InvalidUtf8, error.InvalidOffset => unreachable,
            else => |e| return e,
        };
        changes.appendAssumeCapacity(change.?);
        typed -= 1;
    }
}

/// Delete `rangeOf` every selection. The ranges must not overlap. Mapping a
/// selection through the deletions leaves it on its own text, or a cursor
/// where its text was.
fn deleteEach(
    gpa: Allocator,
    doc: *Document,
    selections: *Selections,
    changes: *std.ArrayList(Change),
    comptime rangeOf: fn (*const Document, Selection) Range,
) !void {
    const items = selections.items.items;
    try changes.ensureUnusedCapacity(gpa, items.len);
    const first = changes.items.len;
    defer selections.map(doc, changes.items[first..]);

    var index = items.len;
    while (index > 0) {
        index -= 1;
        const change = doc.delete(rangeOf(doc, items[index])) catch |err| switch (err) {
            error.InvalidRange => unreachable,
            else => |e| return e,
        };
        changes.appendAssumeCapacity(change orelse continue);
    }
}

fn selected(_: *const Document, sel: Selection) Range {
    return sel.range();
}

/// Selections start at distinct boundaries, so these ranges don't overlap.
fn characterBefore(doc: *const Document, sel: Selection) Range {
    const end = sel.range().start;
    return .{ .start = doc.previousBoundary(end) catch unreachable, .end = end };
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

    var changes: std.ArrayList(Change) = .empty;
    defer changes.deinit(gpa);
    try delete(gpa, &doc, &own, &changes);
    other.map(&doc, changes.items);

    try expectText(&doc, "034789");
    // Back to front; the empty selection at the end deletes nothing.
    try std.testing.expectEqual(2, changes.items.len);
    try std.testing.expectEqual(Range{ .start = 5, .end = 7 }, Range{ .start = changes.items[0].start, .end = changes.items[0].old_end });
    try std.testing.expectEqual(Range{ .start = 1, .end = 3 }, Range{ .start = changes.items[1].start, .end = changes.items[1].old_end });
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

    var changes: std.ArrayList(Change) = .empty;
    defer changes.deinit(gpa);
    try insert(gpa, &doc, &own, "x", &changes);
    other.map(&doc, changes.items);
    try expectText(&doc, "0x123x456789x");
    try expectSelections(own, &.{ .{ .anchor = 2, .head = 4 }, .{ .anchor = 8, .head = 6 }, .point(13) }, 2);
    try expectSelections(other, &.{.{ .anchor = 4, .head = 5 }}, 0);

    // The next keystroke lands after the last, at the end of the text too.
    changes.clearRetainingCapacity();
    try insert(gpa, &doc, &own, "y", &changes);
    try expectText(&doc, "0xy123xy456789xy");
    try expectSelections(own, &.{ .{ .anchor = 3, .head = 5 }, .{ .anchor = 10, .head = 8 }, .point(16) }, 2);

    // Invalid or empty text changes nothing.
    changes.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidUtf8, insert(gpa, &doc, &own, "\xff", &changes));
    try insert(gpa, &doc, &own, "", &changes);
    try std.testing.expectEqual(0, changes.items.len);
    try std.testing.expectEqual(6, doc.version);
}

test "deleteBackward removes the character before every selection" {
    const gpa = std.testing.allocator;
    var changes: std.ArrayList(Change) = .empty;
    defer changes.deinit(gpa);

    // The cursor at the start deletes nothing. The cursor on 'd' deletes
    // 'c', which the cursor on 'c' was on, so the two merge on 'd'.
    var doc = try Document.init("abcdef", gpa);
    defer doc.deinit();
    var own = try Selections.init(gpa, &doc, .{ .anchor = 0, .head = 1 });
    defer own.deinit(gpa);
    try own.add(gpa, &doc, .{ .anchor = 2, .head = 3 });
    try own.add(gpa, &doc, .{ .anchor = 3, .head = 4 });
    try deleteBackward(gpa, &doc, &own, &changes);
    try expectText(&doc, "adef");
    try std.testing.expectEqual(2, changes.items.len);
    try expectSelections(own, &.{ .{ .anchor = 0, .head = 1 }, .{ .anchor = 1, .head = 2 } }, 1);

    // At the end of the text the empty selection stays at the end.
    changes.clearRetainingCapacity();
    var tail = try Document.init("ab", gpa);
    defer tail.deinit();
    var at_end = try Selections.init(gpa, &tail, .point(2));
    defer at_end.deinit(gpa);
    try deleteBackward(gpa, &tail, &at_end, &changes);
    try expectText(&tail, "a");
    try expectSelections(at_end, &.{.point(1)}, 0);

    // An empty document has nothing to delete.
    changes.clearRetainingCapacity();
    var empty = try Document.init("", gpa);
    defer empty.deinit();
    var none = try Selections.init(gpa, &empty, .point(0));
    defer none.deinit(gpa);
    try deleteBackward(gpa, &empty, &none, &changes);
    try std.testing.expectEqual(0, changes.items.len);
    try std.testing.expectEqual(0, empty.version);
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
            var changes: std.ArrayList(Change) = .empty;
            defer changes.deinit(alloc);

            const typed: [600]u8 = @splat('x');
            const result = insert(alloc, &doc, &own, &typed, &changes);
            other.map(&doc, changes.items);

            // `changes` lists every edit made, and they went in before the
            // last selections. Both sets stay on their characters.
            try std.testing.expectEqual(@as(u64, changes.items.len), doc.version);
            try std.testing.expectEqual(text.len + changes.items.len * typed.len, doc.len());
            try std.testing.expectEqual(at.len, own.items.items.len);
            try std.testing.expectEqual(at.len, other.items.items.len);
            for (own.items.items, other.items.items, "ABCD", "abcd", 0..) |mine, theirs, own_mark, other_mark, index| {
                try std.testing.expectEqual(own_mark, doc.rope.byteAt(mine.range().start));
                try std.testing.expectEqual(other_mark, doc.rope.byteAt(theirs.range().start));
                const typed_here = index >= at.len - changes.items.len;
                try std.testing.expectEqual(typed_here, doc.rope.byteAt(mine.range().start - 1) == 'x');
            }
            return result;
        }
    }.typeEverywhere, .{});
}
