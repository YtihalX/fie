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
const file = @import("file.zig");

/// One selection set in a `Buffer`. Ids are never reused.
pub const SelectionSetId = enum(u32) { _ };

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
    selection_sets: std.array_hash_map.Auto(SelectionSetId, Selections),
    next_id: u32,
    /// One command's changes, kept between commands for their capacity.
    changes: std.ArrayList(Change),
    /// Where `save` writes; null for a buffer made without a file.
    location: ?Location,
    /// The line ending of the file, which `save` writes back.
    line_ending: file.LineEnding,

    pub const Location = struct {
        /// Borrowed; it must stay open while the buffer can save.
        dir: std.Io.Dir,
        path: []u8,
    };

    /// Hold `text`, which must be valid UTF-8, with no selection sets and no
    /// file. `grammar`, when given, must outlive the buffer.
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
            .location = null,
            .line_ending = .lf,
        };
    }

    /// Read `path` in `dir` as the buffer's file; `dir` must stay open while
    /// the buffer can save. A missing file gives an empty buffer that `save`
    /// creates. The file must be valid UTF-8. A file whose every LF follows
    /// a CR is held with LF only and saved with CRLF again.
    pub fn open(gpa: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, grammar: ?*const Grammar) !Buffer {
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        const bytes = dir.readFileAlloc(io, path, gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => try gpa.alloc(u8, 0),
            else => |e| return e,
        };
        defer gpa.free(bytes);
        const ending = file.detect(bytes);
        var buffer = try init(gpa, if (ending == .crlf) file.stripCr(bytes) else bytes, grammar);
        buffer.location = .{ .dir = dir, .path = owned };
        buffer.line_ending = ending;
        return buffer;
    }

    /// Write the text to the buffer's file, which it must have, with every
    /// LF in the file's line ending. As in Helix, non-empty text that
    /// doesn't end with LF first gets one, as an edit that every selection
    /// set and the syntax tree follow. The text goes to a temporary file
    /// that then replaces the file and keeps its permissions; through a
    /// symlink, the link's target is replaced. If anything fails, the file
    /// is as it was and the buffer stays dirty.
    pub fn save(self: *Buffer, io: std.Io) !void {
        const location = self.location.?;
        var permissions: ?std.Io.File.Permissions = null;
        var resolved: ?[:0]u8 = null;
        defer if (resolved) |path| self.gpa.free(path);
        if (location.dir.statFile(io, location.path, .{ .follow_symlinks = false })) |stat| {
            permissions = stat.permissions;
            if (stat.kind == .sym_link) {
                resolved = try location.dir.realPathFileAlloc(io, location.path, self.gpa);
                permissions = (try location.dir.statFile(io, resolved.?, .{})).permissions;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        }

        var atomic = try location.dir.createFileAtomic(io, resolved orelse location.path, .{
            .replace = true,
            .permissions = permissions orelse .default_file,
        });
        defer atomic.deinit(io);
        // Creating applies the umask; give the file its old permissions exactly.
        if (permissions) |kept| try atomic.file.setPermissions(io, kept);

        try self.addFinalLineBreak();
        var write_buffer: [16 * 1024]u8 = undefined;
        var writer = atomic.file.writer(io, &write_buffer);
        file.write(&self.document, self.line_ending, &writer.interface) catch return writer.err orelse error.WriteFailed;
        writer.interface.flush() catch return writer.err orelse error.WriteFailed;
        try atomic.replace(io);
        self.document.markSaved();
    }

    pub fn deinit(self: *Buffer) void {
        for (self.selection_sets.values()) |*set| set.deinit(self.gpa);
        self.selection_sets.deinit(self.gpa);
        self.changes.deinit(self.gpa);
        if (self.syntax) |*syn| syn.deinit(self.gpa);
        if (self.location) |location| self.gpa.free(location.path);
        self.document.deinit();
        self.* = undefined;
    }

    /// Add a selection set holding `initial`, whose offsets must be
    /// code-point boundaries in the text.
    pub fn addSelectionSet(self: *Buffer, initial: Selection) Allocator.Error!SelectionSetId {
        const id: SelectionSetId = @fromBackingInt(@intCast(self.next_id));
        var set = try Selections.init(self.gpa, &self.document, initial);
        errdefer set.deinit(self.gpa);
        try self.selection_sets.putNoClobber(self.gpa, id, set);
        self.next_id += 1;
        return id;
    }

    pub fn removeSelectionSet(self: *Buffer, id: SelectionSetId) void {
        var removed = self.selection_sets.fetchSwapRemove(id).?;
        removed.value.deinit(self.gpa);
    }

    pub fn selectionSet(self: *const Buffer, id: SelectionSetId) *const Selections {
        return self.selection_sets.getPtr(id).?;
    }

    /// Add `sel` to the selection set `id` as its primary, as
    /// `Selections.add` does.
    pub fn addSelection(self: *Buffer, id: SelectionSetId, sel: Selection) Allocator.Error!void {
        try self.selection_sets.getPtr(id).?.add(self.gpa, &self.document, sel);
    }

    /// Run `cmd` at the selection set `id`. Its changes then go to every
    /// other selection set and to the syntax tree, also when it fails
    /// partway, before its result is returned.
    pub fn run(self: *Buffer, id: SelectionSetId, cmd: Command) !void {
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

    fn addFinalLineBreak(self: *Buffer) !void {
        const doc = &self.document;
        if (doc.len() == 0 or doc.rope.byteAt(doc.len() - 1) == '\n') return;
        if (self.syntax != null and doc.len() + 1 > std.math.maxInt(u32)) return error.DocumentTooLarge;
        self.changes.clearRetainingCapacity();
        try self.changes.ensureUnusedCapacity(self.gpa, 1);
        self.changes.appendAssumeCapacity((try doc.insert(doc.len(), "\n")).?);
        self.follow(null);
    }

    /// Pass the last edit's changes to every selection set but `author`'s,
    /// which the command placed itself, and to the syntax tree.
    fn follow(self: *Buffer, author: ?SelectionSetId) void {
        for (self.selection_sets.keys(), self.selection_sets.values()) |id, *set| {
            if (author != null and id == author.?) continue;
            set.map(&self.document, self.changes.items);
        }
        // Edits keep a document with a syntax tree under 4 GiB.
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
    try expectSelections(buffer.selectionSet(agent), &.{.{ .anchor = 8, .head = 9 }});
    // The user's cursor stays on the 'a' of the second `ab`.
    try expectSelections(buffer.selectionSet(user), &.{.{ .anchor = 25, .head = 26 }});

    // The tree follows, so `#lua-match?` now makes `AB` a constant.
    try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);
    var spans: std.ArrayList(Highlight) = .empty;
    defer spans.deinit(gpa);
    try buffer.highlights(.{ .start = 6, .end = 8 }, &spans);
    try std.testing.expectEqualSlices(Highlight, &.{.{ .range = .{ .start = 6, .end = 8 }, .id = .constant }}, spans.items);

    // A removed set's id isn't reused, and commands run without it.
    buffer.removeSelectionSet(user);
    const again = try buffer.addSelectionSet(.point(0));
    try std.testing.expect(again != user and again != agent);
    try buffer.run(agent, .delete_backward);
    try expectText(&buffer.document, "const A = 1;\nconst cd = ab;\n");
    try expectSelections(buffer.selectionSet(again), &.{.{ .anchor = 0, .head = 1 }});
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
    try expectSelections(buffer.selectionSet(mover), &.{.{ .anchor = 1, .head = 2 }});
    try expectSelections(buffer.selectionSet(watcher), &.{.{ .anchor = 2, .head = 3 }});

    try buffer.run(mover, .delete);
    try expectText(&buffer.document, "ac");
    try expectSelections(buffer.selectionSet(watcher), &.{.{ .anchor = 1, .head = 2 }});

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
            try std.testing.expectEqual(at.len, buffer.selectionSet(other).items.items.len);
            for (buffer.selectionSet(other).items.items, "abcd") |theirs, mark| {
                try std.testing.expectEqual(mark, buffer.document.rope.byteAt(theirs.range().start));
            }
            return result;
        }
    }.typeEverywhere, .{&grammar});
}

fn readBack(dir: std.Io.Dir, path: []const u8) ![]u8 {
    return dir.readFileAlloc(std.testing.io, path, std.testing.allocator, .unlimited);
}

test "Buffer saves a file as it opened it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // LF, CRLF, mixed and empty files come back byte for byte.
    for ([_][]const u8{ "a\nb\n", "a\r\nb\r\n", "a\r\nb\nc\r\n", "" }, 0..) |contents, index| {
        var name_buffer: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "f{d}.txt", .{index});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = contents });
        var buffer = try Buffer.open(gpa, io, tmp.dir, name, null);
        defer buffer.deinit();
        try buffer.save(io);
        const saved = try readBack(tmp.dir, name);
        defer gpa.free(saved);
        try std.testing.expectEqualStrings(contents, saved);
    }
}

test "Buffer keeps a CRLF file's line endings through edits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var grammar = try Grammar.init(gpa, tree_sitter_zig(), zig_highlights);
    defer grammar.deinit(gpa);

    try tmp.dir.writeFile(io, .{ .sub_path = "crlf.txt", .data = "a\r\nb" });
    var buffer = try Buffer.open(gpa, io, tmp.dir, "crlf.txt", &grammar);
    defer buffer.deinit();
    try expectText(&buffer.document, "a\nb");

    const id = try buffer.addSelectionSet(.{ .anchor = 2, .head = 3 });
    try buffer.run(id, .{ .insert = "x\n" });
    const version = buffer.document.version;
    try std.testing.expect(buffer.document.dirty);
    try buffer.save(io);
    try std.testing.expect(!buffer.document.dirty);

    // Saving added the missing final line break as one more edit, which the
    // selections and the tree followed; the cursor stays on 'b'.
    try expectText(&buffer.document, "a\nx\nb\n");
    try std.testing.expectEqual(version + 1, buffer.document.version);
    try std.testing.expectEqual(buffer.document.version, buffer.syntax.?.version);
    try expectSelections(buffer.selectionSet(id), &.{.{ .anchor = 4, .head = 5 }});
    const saved = try readBack(tmp.dir, "crlf.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("a\r\nx\r\nb\r\n", saved);

    // Saving again adds nothing.
    try buffer.save(io);
    try std.testing.expectEqual(version + 1, buffer.document.version);
}

test "Buffer opens a missing file empty and refuses one that isn't UTF-8" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buffer = try Buffer.open(gpa, io, tmp.dir, "new.txt", null);
    defer buffer.deinit();
    try std.testing.expectEqual(0, buffer.document.len());
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.run(id, .{ .insert = "hi" });
    try buffer.save(io);
    // The cursor at the end now covers the added line break.
    try expectText(&buffer.document, "hi\n");
    try expectSelections(buffer.selectionSet(id), &.{.{ .anchor = 2, .head = 3 }});
    const saved = try readBack(tmp.dir, "new.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("hi\n", saved);

    try tmp.dir.writeFile(io, .{ .sub_path = "latin1.txt", .data = "caf\xe9" });
    try std.testing.expectError(error.InvalidUtf8, Buffer.open(gpa, io, tmp.dir, "latin1.txt", null));
}

test "Buffer saving keeps permissions and symlinks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 0o666 is wider than the usual umask lets a new file be.
    const permissions: std.Io.File.Permissions = @fromBackingInt(0o666);
    try tmp.dir.writeFile(io, .{ .sub_path = "real.txt", .data = "a\n" });
    try tmp.dir.setFilePermissions(io, "real.txt", permissions, .{});
    try tmp.dir.symLink(io, "real.txt", "link.txt", .{});

    var buffer = try Buffer.open(gpa, io, tmp.dir, "link.txt", null);
    defer buffer.deinit();
    const id = try buffer.addSelectionSet(.point(0));
    try buffer.run(id, .{ .insert = "b" });
    try buffer.save(io);

    const link = try tmp.dir.statFile(io, "link.txt", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, link.kind);
    const real = try tmp.dir.statFile(io, "real.txt", .{});
    try std.testing.expectEqual(@as(u32, 0o666), @backingInt(real.permissions) & 0o777);
    const saved = try readBack(tmp.dir, "real.txt");
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("ba\n", saved);
}
