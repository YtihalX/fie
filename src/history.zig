const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const Document = document.Document;
const ByteOffset = document.ByteOffset;
const Range = document.Range;
const Change = document.Change;
const selection = @import("selection.zig");
const Selection = selection.Selection;
const Selections = selection.Selections;
const SelectionSetId = @import("buffer.zig").SelectionSetId;

/// The edits of one text transform, each with the text it removed and
/// inserted, so they can be undone and redone. Text transforms edit
/// through it instead of calling `Document` directly.
pub const Transaction = struct {
    /// One per edit, in the order made.
    changes: std.ArrayList(Change) = .empty,
    /// Each edit's text, in order: the bytes it removed, then the bytes it
    /// inserted. Their lengths come from its change.
    text: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Transaction, gpa: Allocator) void {
        self.changes.deinit(gpa);
        self.text.deinit(gpa);
        self.* = undefined;
    }

    pub fn clear(self: *Transaction) void {
        self.changes.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
    }

    /// Replace as `Document.replace` does and record the edit with the text
    /// it removes and inserts. `range` must lie within the text. When it
    /// fails, neither the document nor the transaction changes.
    pub fn replace(self: *Transaction, gpa: Allocator, doc: *Document, range: Range, text: []const u8) !void {
        std.debug.assert(range.start <= range.end and range.end <= doc.len());
        const removed = range.end - range.start;
        try self.changes.ensureUnusedCapacity(gpa, 1);
        try self.text.ensureUnusedCapacity(gpa, removed + text.len);
        // Copy the removed text while it still exists; it counts only once
        // replaced.
        doc.rope.copyRange(range.start, self.text.unusedCapacitySlice()[0..removed]);
        const change = try doc.replace(range, text) orelse return;
        self.text.items.len += removed;
        self.text.appendSliceAssumeCapacity(text);
        self.changes.appendAssumeCapacity(change);
    }

    /// Undo `self`'s edits in `doc`, which must be as they left it, newest
    /// first, recording the inverse edits in `out`. When it fails partway,
    /// `out` holds the inverse edits made.
    pub fn undo(self: *const Transaction, gpa: Allocator, doc: *Document, out: *Transaction) error{ OutOfMemory, VersionOverflow }!void {
        var end = self.text.items.len;
        var index = self.changes.items.len;
        while (index > 0) {
            index -= 1;
            const change = self.changes.items[index];
            const removed = change.old_end - change.start;
            end -= removed + (change.new_end - change.start);
            const range: Range = .{ .start = change.start, .end = change.new_end };
            try expectValid(out.replace(gpa, doc, range, self.text.items[end..][0..removed]));
        }
    }

    /// Redo `self`'s edits in `doc`, which must be as they found it, in the
    /// order made, recording them in `out`. When it fails partway, `out`
    /// holds the edits made.
    pub fn redo(self: *const Transaction, gpa: Allocator, doc: *Document, out: *Transaction) error{ OutOfMemory, VersionOverflow }!void {
        var start: usize = 0;
        for (self.changes.items) |change| {
            const removed = change.old_end - change.start;
            const inserted = change.new_end - change.start;
            const range: Range = .{ .start = change.start, .end = change.old_end };
            try expectValid(out.replace(gpa, doc, range, self.text.items[start + removed ..][0..inserted]));
            start += removed + inserted;
        }
    }

    /// Edits replayed on the text they were made on are valid, so only
    /// running out of memory or versions can stop them.
    fn expectValid(result: anytype) error{ OutOfMemory, VersionOverflow }!void {
        result catch |err| switch (err) {
            error.OutOfMemory, error.VersionOverflow => |e| return e,
            else => unreachable,
        };
    }
};

/// A copy of one selection set.
pub const Snapshot = struct {
    /// At least `len` long; the copy is its first `len` selections.
    buffer: []Selection,
    len: usize,
    primary: usize,

    pub fn copy(gpa: Allocator, set: *const Selections) Allocator.Error!Snapshot {
        return .{ .buffer = try gpa.dupe(Selection, set.items.items), .len = set.items.items.len, .primary = set.primary };
    }

    /// Room for a copy of up to `capacity` selections, made later by `fill`.
    pub fn reserve(gpa: Allocator, capacity: usize) Allocator.Error!Snapshot {
        return .{ .buffer = try gpa.alloc(Selection, capacity), .len = 0, .primary = 0 };
    }

    pub fn fill(self: *Snapshot, set: *const Selections) void {
        const items = set.items.items;
        @memcpy(self.buffer[0..items.len], items);
        self.len = items.len;
        self.primary = set.primary;
    }

    pub fn deinit(self: *Snapshot, gpa: Allocator) void {
        gpa.free(self.buffer);
        self.* = undefined;
    }

    /// Make room for a copy of up to `capacity` selections, keeping this one.
    pub fn ensureCapacity(self: *Snapshot, gpa: Allocator, capacity: usize) Allocator.Error!void {
        if (self.buffer.len < capacity) self.buffer = try gpa.realloc(self.buffer, capacity);
    }

    /// Make `set` this copy again. `set.items` must have room for `len`.
    pub fn restore(self: *const Snapshot, set: *Selections) void {
        set.items.clearRetainingCapacity();
        set.items.appendSliceAssumeCapacity(self.buffer[0..self.len]);
        set.primary = self.primary;
    }
};

/// What one undo step changed: the transactions of one or more edits.
pub const Entry = struct {
    /// In the order made; never empty.
    transactions: std.ArrayList(Transaction),
    /// The selection set the edits were made at, with its selections before
    /// the first and after the last; null for edits no set made.
    author: ?Author,

    pub const Author = struct {
        id: SelectionSetId,
        before: Snapshot,
        after: Snapshot,
    };

    pub fn deinit(self: *Entry, gpa: Allocator) void {
        for (self.transactions.items) |*tx| tx.deinit(gpa);
        self.transactions.deinit(gpa);
        if (self.author) |*author| {
            author.before.deinit(gpa);
            author.after.deinit(gpa);
        }
        self.* = undefined;
    }

    /// Undo every edit in `doc`, newest first, recording the inverse edits
    /// in `out`, as `Transaction.undo` does.
    pub fn undo(self: *const Entry, gpa: Allocator, doc: *Document, out: *Transaction) error{ OutOfMemory, VersionOverflow }!void {
        var index = self.transactions.items.len;
        while (index > 0) {
            index -= 1;
            try self.transactions.items[index].undo(gpa, doc, out);
        }
    }

    /// Redo every edit in `doc` in the order made, recording them in `out`,
    /// as `Transaction.redo` does.
    pub fn redo(self: *const Entry, gpa: Allocator, doc: *Document, out: *Transaction) error{ OutOfMemory, VersionOverflow }!void {
        for (self.transactions.items) |*tx| try tx.redo(gpa, doc, out);
    }
};

/// A linear undo history: a new entry discards what could be redone.
pub const History = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// `entries[0..position]` can be undone, `entries[position..]` redone.
    position: usize = 0,
    /// The position whose text was last saved; null once an entry it needs
    /// was discarded.
    saved: ?usize = 0,
    /// The next entry's list of transactions, allocated by `reserve`.
    spare: std.ArrayList(Transaction) = .empty,

    pub fn deinit(self: *History, gpa: Allocator) void {
        for (self.entries.items) |*entry| entry.deinit(gpa);
        self.entries.deinit(gpa);
        self.spare.deinit(gpa);
        self.* = undefined;
    }

    /// Make room for one `push`, so recording an edit already made can't
    /// fail.
    pub fn reserve(self: *History, gpa: Allocator) Allocator.Error!void {
        try self.entries.ensureUnusedCapacity(gpa, 1);
        try self.spare.ensureTotalCapacity(gpa, 1);
    }

    /// Record `tx`, which must hold edits, and `author` as the newest entry,
    /// discarding what could be redone. A `reserve` must have succeeded
    /// since the last push.
    pub fn push(self: *History, gpa: Allocator, tx: Transaction, author: ?Entry.Author) void {
        std.debug.assert(tx.changes.items.len > 0);
        for (self.entries.items[self.position..]) |*discarded| discarded.deinit(gpa);
        self.entries.shrinkRetainingCapacity(self.position);
        if (self.saved) |saved| {
            if (saved > self.position) self.saved = null;
        }
        var transactions = self.spare;
        self.spare = .empty;
        transactions.appendAssumeCapacity(tx);
        self.entries.appendAssumeCapacity(.{ .transactions = transactions, .author = author });
        self.position += 1;
    }
};

fn expectText(doc: *const Document, expected: []const u8) !void {
    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "Transaction undoes and redoes its edits" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("hello world", gpa);
    defer doc.deinit();

    // Back to front, as a text transform edits: replace "world", delete the
    // space, replace "hello", then insert at the start.
    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try tx.replace(gpa, &doc, .{ .start = 6, .end = 11 }, "zig");
    try tx.replace(gpa, &doc, .{ .start = 5, .end = 6 }, "");
    try tx.replace(gpa, &doc, .{ .start = 0, .end = 5 }, "hi");
    try tx.replace(gpa, &doc, .{ .start = 0, .end = 0 }, "> ");
    try expectText(&doc, "> hizig");
    try std.testing.expectEqual(4, tx.changes.items.len);
    try std.testing.expectEqualStrings("worldzig hellohi> ", tx.text.items);

    var out: Transaction = .{};
    defer out.deinit(gpa);
    try tx.undo(gpa, &doc, &out);
    try expectText(&doc, "hello world");
    try std.testing.expectEqual(4, out.changes.items.len);

    out.clear();
    try tx.redo(gpa, &doc, &out);
    try expectText(&doc, "> hizig");
    // Redo makes the same edits at the same offsets.
    for (tx.changes.items, out.changes.items) |made, redone| {
        try std.testing.expectEqual(made.start, redone.start);
        try std.testing.expectEqual(made.old_end, redone.old_end);
        try std.testing.expectEqual(made.new_end, redone.new_end);
    }
    try std.testing.expectEqual(12, doc.version);
}

test "Transaction records nothing for an empty edit" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("ab", gpa);
    defer doc.deinit();
    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try tx.replace(gpa, &doc, .{ .start = 1, .end = 1 }, "");
    try std.testing.expectEqual(0, tx.changes.items.len);
    try std.testing.expectEqual(0, tx.text.items.len);
}
