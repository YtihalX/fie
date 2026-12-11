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

/// The edits of one text transform, each with the text it removed or
/// inserted, so they can be undone and redone. Text transforms edit
/// through it instead of calling `Document` directly.
pub const Transaction = struct {
    /// One per edit, in the order made; each is a pure insert or delete.
    changes: std.ArrayList(Change) = .empty,
    /// Each edit's text, in order: the bytes a delete removed or an insert
    /// added.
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

    /// Insert as `Document.insert` does and record the edit. When it fails,
    /// neither the document nor the transaction changes.
    pub fn insert(self: *Transaction, gpa: Allocator, doc: *Document, at: ByteOffset, text: []const u8) !void {
        try self.changes.ensureUnusedCapacity(gpa, 1);
        try self.text.ensureUnusedCapacity(gpa, text.len);
        const change = try doc.insert(at, text) orelse return;
        self.text.appendSliceAssumeCapacity(text);
        self.changes.appendAssumeCapacity(change);
    }

    /// Delete as `Document.delete` does and record the edit with the text it
    /// removes. `range` must lie within the text. When it fails, neither the
    /// document nor the transaction changes.
    pub fn delete(self: *Transaction, gpa: Allocator, doc: *Document, range: Range) !void {
        std.debug.assert(range.start <= range.end and range.end <= doc.len());
        const len = range.end - range.start;
        try self.changes.ensureUnusedCapacity(gpa, 1);
        try self.text.ensureUnusedCapacity(gpa, len);
        // Copy the text while it still exists; it counts only once deleted.
        doc.rope.copyRange(range.start, self.text.unusedCapacitySlice()[0..len]);
        const change = try doc.delete(range) orelse return;
        self.text.items.len += len;
        self.changes.appendAssumeCapacity(change);
    }

    /// Replace `range`, which must lie within the text at code-point
    /// boundaries, with `text`: an insert at its end, then a delete of it,
    /// both recorded. An empty range only inserts and empty text only
    /// deletes. When it fails, neither the document nor the transaction
    /// changes.
    pub fn replace(self: *Transaction, gpa: Allocator, doc: *Document, range: Range, text: []const u8) !void {
        if (range.start == range.end) return self.insert(gpa, doc, range.start, text);
        if (text.len == 0) return self.delete(gpa, doc, range);
        if (doc.version > std.math.maxInt(u64) - 2) return error.VersionOverflow;
        try self.changes.ensureUnusedCapacity(gpa, 2);
        try self.text.ensureUnusedCapacity(gpa, text.len + range.end - range.start);
        // Only the insert can fail, so it goes first; the delete then has
        // its room and version reserved.
        try self.insert(gpa, doc, range.end, text);
        self.delete(gpa, doc, range) catch unreachable;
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
            if (change.new_end > change.start) {
                end -= change.new_end - change.start;
                try expectValid(out.delete(gpa, doc, .{ .start = change.start, .end = change.new_end }));
            } else {
                const len = change.old_end - change.start;
                end -= len;
                try expectValid(out.insert(gpa, doc, change.start, self.text.items[end..][0..len]));
            }
        }
    }

    /// Redo `self`'s edits in `doc`, which must be as they found it, in the
    /// order made, recording them in `out`. When it fails partway, `out`
    /// holds the edits made.
    pub fn redo(self: *const Transaction, gpa: Allocator, doc: *Document, out: *Transaction) error{ OutOfMemory, VersionOverflow }!void {
        var start: usize = 0;
        for (self.changes.items) |change| {
            if (change.new_end > change.start) {
                const len = change.new_end - change.start;
                try expectValid(out.insert(gpa, doc, change.start, self.text.items[start..][0..len]));
                start += len;
            } else {
                try expectValid(out.delete(gpa, doc, .{ .start = change.start, .end = change.old_end }));
                start += change.old_end - change.start;
            }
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

    // Back to front, as a text transform edits: replace "world", then "hello".
    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try tx.delete(gpa, &doc, .{ .start = 6, .end = 11 });
    try tx.insert(gpa, &doc, 6, "zig");
    try tx.delete(gpa, &doc, .{ .start = 0, .end = 5 });
    try tx.insert(gpa, &doc, 0, "hi");
    try expectText(&doc, "hi zig");
    try std.testing.expectEqualStrings("worldzighellohi", tx.text.items);

    var out: Transaction = .{};
    defer out.deinit(gpa);
    try tx.undo(gpa, &doc, &out);
    try expectText(&doc, "hello world");
    try std.testing.expectEqual(4, out.changes.items.len);

    out.clear();
    try tx.redo(gpa, &doc, &out);
    try expectText(&doc, "hi zig");
    try std.testing.expectEqual(12, doc.version);
}

test "Transaction records nothing for an empty edit" {
    const gpa = std.testing.allocator;
    var doc = try Document.init("ab", gpa);
    defer doc.deinit();
    var tx: Transaction = .{};
    defer tx.deinit(gpa);
    try tx.delete(gpa, &doc, .{ .start = 1, .end = 1 });
    try tx.insert(gpa, &doc, 1, "");
    try std.testing.expectEqual(0, tx.changes.items.len);
    try std.testing.expectEqual(0, tx.text.items.len);
}
