const std = @import("std");
const Rope = @import("rope.zig").Rope;
pub const Point = @import("rope.zig").Point;

pub const ByteOffset = usize;

/// The half-open byte range `[start, end)`.
pub const Range = struct {
    start: ByteOffset,
    end: ByteOffset,
};

/// One applied edit: `[start, old_end)` before the edit became
/// `[start, new_end)` after it. The points give the same three offsets as
/// rows and byte columns: `start_point` and `old_end_point` in the text
/// before the edit, `new_end_point` in the text after it. A delete's
/// `old_end_point` can't be recovered once its text is gone, so the edit
/// records it.
pub const Change = struct {
    start: ByteOffset,
    old_end: ByteOffset,
    new_end: ByteOffset,
    start_point: Point,
    old_end_point: Point,
    new_end_point: Point,
    /// The document version after the edit.
    version: u64,
};

pub const Document = struct {
    /// Edit through `Document` so the text stays valid UTF-8 and `version`
    /// and `dirty` stay in step with it.
    rope: Rope,
    version: u64,
    dirty: bool,

    /// Start clean at version 0. `initial_text` must be valid UTF-8.
    pub fn init(initial_text: []const u8, allocator: std.mem.Allocator) !Document {
        if (!std.unicode.utf8ValidateSlice(initial_text)) return error.InvalidUtf8;
        return .{
            .rope = try Rope.init(initial_text, allocator),
            .version = 0,
            .dirty = false,
        };
    }

    pub fn deinit(self: *Document) void {
        self.rope.deinit();
    }

    /// Length in bytes.
    pub fn len(self: *const Document) usize {
        return self.rope.length();
    }

    pub fn lineCount(self: *const Document) usize {
        return self.rope.lineCount();
    }

    /// Insert valid UTF-8 at a code-point boundary. Empty text changes
    /// nothing and returns `null`.
    pub fn insert(self: *Document, offset: ByteOffset, text: []const u8) !?Change {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        if (!self.isBoundary(offset)) return error.InvalidOffset;
        if (text.len == 0) return null;

        const version = std.math.add(u64, self.version, 1) catch return error.VersionOverflow;
        const start_point = self.rope.offsetToPoint(offset);
        try self.rope.insert(offset, text);
        self.version = version;
        self.dirty = true;
        return .{
            .start = offset,
            .old_end = offset,
            .new_end = offset + text.len,
            .start_point = start_point,
            .old_end_point = start_point,
            .new_end_point = self.rope.offsetToPoint(offset + text.len),
            .version = version,
        };
    }

    /// Delete a range whose endpoints are code-point boundaries. An empty
    /// range changes nothing and returns `null`.
    pub fn delete(self: *Document, range: Range) !?Change {
        try self.checkRange(range);
        if (range.start == range.end) return null;

        const version = std.math.add(u64, self.version, 1) catch return error.VersionOverflow;
        const start_point = self.rope.offsetToPoint(range.start);
        const old_end_point = self.rope.offsetToPoint(range.end);
        self.rope.deleteRange(range.start, range.end);
        self.version = version;
        self.dirty = true;
        return .{
            .start = range.start,
            .old_end = range.end,
            .new_end = range.start,
            .start_point = start_point,
            .old_end_point = old_end_point,
            .new_end_point = start_point,
            .version = version,
        };
    }

    /// Copy a range whose endpoints are code-point boundaries. The caller
    /// frees the copy with `allocator`.
    pub fn slice(self: *const Document, range: Range, allocator: std.mem.Allocator) ![]u8 {
        try self.checkRange(range);
        const bytes = try allocator.alloc(u8, range.end - range.start);
        self.rope.copyRange(range.start, bytes);
        return bytes;
    }

    /// Convert an offset at a code-point boundary to its point.
    pub fn offsetToPoint(self: *const Document, offset: ByteOffset) !Point {
        if (!self.isBoundary(offset)) return error.InvalidOffset;
        return self.rope.offsetToPoint(offset);
    }

    /// Convert a point to its offset. The row must exist, and the column must
    /// be a code-point boundary no further than the row's LF or the end of
    /// the text.
    pub fn pointToOffset(self: *const Document, point: Point) !ByteOffset {
        const line_count = self.lineCount();
        if (point.row >= line_count) return error.InvalidPoint;
        const start = self.rope.pointToOffset(.{ .row = point.row, .column = 0 });
        const end = if (point.row + 1 < line_count)
            self.rope.pointToOffset(.{ .row = point.row + 1, .column = 0 }) - 1
        else
            self.len();
        if (point.column > end - start) return error.InvalidPoint;
        const offset = start + point.column;
        if (!self.isBoundary(offset)) return error.InvalidPoint;
        return offset;
    }

    fn checkRange(self: *const Document, range: Range) error{InvalidRange}!void {
        if (range.start > range.end or !self.isBoundary(range.start) or !self.isBoundary(range.end)) {
            return error.InvalidRange;
        }
    }

    /// Whether `offset` lies in `[0, len()]` and not inside a UTF-8 sequence.
    fn isBoundary(self: *const Document, offset: ByteOffset) bool {
        const length = self.len();
        if (offset >= length) return offset == length;
        // UTF-8 continuation bytes have the form 0b10xxxxxx.
        return (self.rope.byteAt(offset) & 0xC0) != 0x80;
    }
};

test "Document edits report byte spans and advance the version" {
    var doc = try Document.init("héllo", std.testing.allocator);
    defer doc.deinit();
    try std.testing.expectEqual(@as(u64, 0), doc.version);
    try std.testing.expect(!doc.dirty);

    try std.testing.expectEqual(@as(?Change, .{
        .start = 6,
        .old_end = 6,
        .new_end = 13,
        .start_point = .{ .row = 0, .column = 6 },
        .old_end_point = .{ .row = 0, .column = 6 },
        .new_end_point = .{ .row = 0, .column = 13 },
        .version = 1,
    }), try doc.insert(6, " wörld"));
    try std.testing.expectEqual(@as(?Change, .{
        .start = 1,
        .old_end = 3,
        .new_end = 1,
        .start_point = .{ .row = 0, .column = 1 },
        .old_end_point = .{ .row = 0, .column = 3 },
        .new_end_point = .{ .row = 0, .column = 1 },
        .version = 2,
    }), try doc.delete(.{ .start = 1, .end = 3 }));
    try std.testing.expectEqual(@as(u64, 2), doc.version);
    try std.testing.expect(doc.dirty);

    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("hllo wörld", text);
}

test "Document reports the points of each edit" {
    var doc = try Document.init("ab\ncd", std.testing.allocator);
    defer doc.deinit();

    // Offset 3 starts row 1 before the delete and is (0, 3) after it.
    const deleted = (try doc.delete(.{ .start = 2, .end = 3 })).?;
    try std.testing.expectEqual(Point{ .row = 0, .column = 2 }, deleted.start_point);
    try std.testing.expectEqual(Point{ .row = 1, .column = 0 }, deleted.old_end_point);
    try std.testing.expectEqual(Point{ .row = 0, .column = 2 }, deleted.new_end_point);

    // "abcd" becomes "ax\nybcd".
    const inserted = (try doc.insert(1, "x\ny")).?;
    try std.testing.expectEqual(Point{ .row = 0, .column = 1 }, inserted.start_point);
    try std.testing.expectEqual(Point{ .row = 0, .column = 1 }, inserted.old_end_point);
    try std.testing.expectEqual(Point{ .row = 1, .column = 1 }, inserted.new_end_point);
}

test "Document rejects invalid edits and ignores empty ones" {
    try std.testing.expectError(error.InvalidUtf8, Document.init("\xff", std.testing.allocator));

    var doc = try Document.init("aé", std.testing.allocator);
    defer doc.deinit();

    // Offset 2 falls inside "é", and offset 4 is past the end.
    try std.testing.expectError(error.InvalidUtf8, doc.insert(1, "\xc3"));
    try std.testing.expectError(error.InvalidOffset, doc.insert(2, "x"));
    try std.testing.expectError(error.InvalidOffset, doc.insert(4, "x"));
    try std.testing.expectError(error.InvalidOffset, doc.insert(2, ""));
    try std.testing.expectError(error.InvalidRange, doc.delete(.{ .start = 0, .end = 2 }));
    try std.testing.expectError(error.InvalidRange, doc.delete(.{ .start = 2, .end = 2 }));
    try std.testing.expectError(error.InvalidRange, doc.delete(.{ .start = 3, .end = 1 }));
    try std.testing.expectError(error.InvalidRange, doc.delete(.{ .start = 0, .end = 4 }));
    try std.testing.expectError(error.InvalidRange, doc.slice(.{ .start = 2, .end = 3 }, std.testing.allocator));

    try std.testing.expectEqual(@as(?Change, null), try doc.insert(3, ""));
    try std.testing.expectEqual(@as(?Change, null), try doc.delete(.{ .start = 1, .end = 1 }));
    try std.testing.expectEqual(@as(u64, 0), doc.version);

    doc.version = std.math.maxInt(u64);
    try std.testing.expectError(error.VersionOverflow, doc.insert(0, "x"));
    try std.testing.expectError(error.VersionOverflow, doc.delete(.{ .start = 0, .end = 1 }));
    try std.testing.expectEqual(std.math.maxInt(u64), doc.version);
    try std.testing.expect(!doc.dirty);

    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("aé", text);
}

test "Document keeps its state when allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn paste(alloc: std.mem.Allocator) !void {
            const original = "prefix\nsuffix";
            const pasted: [6000]u8 = @splat('x');
            var doc = try Document.init(original, alloc);
            defer doc.deinit();

            _ = doc.insert("prefix\n".len, &pasted) catch |err| {
                try std.testing.expectEqual(@as(u64, 0), doc.version);
                try std.testing.expect(!doc.dirty);
                const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
                defer std.testing.allocator.free(text);
                try std.testing.expectEqualStrings(original, text);
                return err;
            };
        }
    }.paste, .{});
}

test "Document finds code-point boundaries across rope leaves" {
    // Rope.init stores these 2048 bytes in two 1024-byte leaves, so "é"
    // starts at the end of the first leaf and ends in the second.
    var text: [2048]u8 = @splat('a');
    @memcpy(text[1023..1025], "é");
    var doc = try Document.init(&text, std.testing.allocator);
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 1024), doc.rope.root.internal.left_summary.bytes);

    try std.testing.expectError(error.InvalidOffset, doc.insert(1024, "x"));
    try std.testing.expectError(error.InvalidRange, doc.delete(.{ .start = 1023, .end = 1024 }));

    const copy = try doc.slice(.{ .start = 1023, .end = 1025 }, std.testing.allocator);
    defer std.testing.allocator.free(copy);
    try std.testing.expectEqualStrings("é", copy);
}

test "Document converts offsets and points at code-point boundaries" {
    // Bytes: 'a' at 0, "é" at 1-2, LF at 3, 'b' at 4, and EOF at 5.
    var doc = try Document.init("aé\nb", std.testing.allocator);
    defer doc.deinit();

    try std.testing.expectEqual(Point{ .row = 0, .column = 3 }, try doc.offsetToPoint(3));
    try std.testing.expectEqual(Point{ .row = 1, .column = 1 }, try doc.offsetToPoint(5));
    try std.testing.expectEqual(@as(ByteOffset, 3), try doc.pointToOffset(.{ .row = 0, .column = 3 }));
    try std.testing.expectEqual(@as(ByteOffset, 5), try doc.pointToOffset(.{ .row = 1, .column = 1 }));

    try std.testing.expectError(error.InvalidOffset, doc.offsetToPoint(2));
    try std.testing.expectError(error.InvalidOffset, doc.offsetToPoint(6));
    try std.testing.expectError(error.InvalidPoint, doc.pointToOffset(.{ .row = 0, .column = 2 }));
    try std.testing.expectError(error.InvalidPoint, doc.pointToOffset(.{ .row = 0, .column = 4 }));
    try std.testing.expectError(error.InvalidPoint, doc.pointToOffset(.{ .row = 1, .column = 2 }));
    try std.testing.expectError(error.InvalidPoint, doc.pointToOffset(.{ .row = 2, .column = 0 }));
}
