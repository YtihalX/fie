const std = @import("std");
const Key = @import("key.zig").Key;
const action = @import("action.zig");
const Action = action.Action;
const keymap = @import("keymap.zig");
const Binding = keymap.Binding;
const Keymap = keymap.Keymap;
const transform = @import("transform.zig");
const TextTransform = transform.TextTransform;
const SelectionTransform = transform.SelectionTransform;
const buffer_module = @import("buffer.zig");
const Buffer = buffer_module.Buffer;
const SelectionSetId = buffer_module.SelectionSetId;
const selection = @import("selection.zig");
const Selection = selection.Selection;
const Selections = selection.Selections;
const Motion = selection.Motion;

pub const Mode = enum { normal, insert, select };

/// One person's view of a buffer: a selection set in it, a mode, and the
/// keys typed so far of a binding that isn't complete. Keys go through the
/// current mode's table of `keymap` into actions.
pub const View = struct {
    /// Borrowed; must outlive the view.
    buffer: *Buffer,
    selections: SelectionSetId,
    keymap: *const Keymap,
    mode: Mode = .normal,
    /// A count typed in normal or select mode.
    count: ?usize = null,
    /// The nested table a prefix such as `g` reached.
    prefix: ?[]const Binding = null,

    /// A view whose selection set holds `initial`, in normal mode.
    pub fn init(buffer: *Buffer, initial: Selection, map: *const Keymap) std.mem.Allocator.Error!View {
        return .{ .buffer = buffer, .selections = try buffer.addSelectionSet(initial), .keymap = map };
    }

    /// Remove the view's selection set from its buffer.
    pub fn deinit(self: *View) void {
        self.buffer.removeSelectionSet(self.selections);
        self.* = undefined;
    }

    /// The view's selections.
    pub fn selectionSet(self: *const View) *const Selections {
        return self.buffer.selectionSet(self.selections);
    }

    /// Handle one key. A key bound to actions performs them with the count
    /// typed before it; a key bound to a table waits for the next key. In
    /// normal and select mode an unbound digit adds to the count, `0` only
    /// after another digit; in insert mode an unbound character without
    /// Ctrl or Alt is typed. Any other unbound key cancels a count or prefix.
    pub fn handle(self: *View, key: Key) !void {
        const bindings = self.prefix orelse self.keymap.table(self.mode);
        if (keymap.lookup(bindings, key)) |then| switch (then) {
            .table => |nested| {
                self.prefix = nested;
                return;
            },
            .actions => |actions| {
                const count = self.count;
                self.clearPending();
                // Actions stop at the first error; the ones before it stay.
                for (actions) |each| try self.perform(each, count);
                return;
            },
        };

        const was_prefixed = self.prefix != null;
        const count = self.count;
        self.clearPending();
        if (was_prefixed or key.ctrl or key.alt) return;
        const c = switch (key.code) {
            .char => |c| c,
            else => return,
        };
        switch (self.mode) {
            .normal, .select => if (c >= '0' and c <= '9' and (c != '0' or count != null)) {
                self.count = (count orelse 0) *| 10 +| (c - '0');
            },
            .insert => {
                var bytes: [4]u8 = undefined;
                // A key holds a Unicode scalar value.
                const len = std.unicode.utf8Encode(c, &bytes) catch unreachable;
                try self.perform(.{ .buffer = .{ .edit = .insert(bytes[0..len]) } }, null);
            },
        }
    }

    /// Carry out `action`. Moves by characters or words and line selection
    /// multiply by `count`, and undo and redo repeat; other actions ignore
    /// it.
    pub fn perform(self: *View, act: Action, count: ?usize) !void {
        const times = count orelse 1;
        switch (act) {
            .buffer => |buffer_action| switch (buffer_action) {
                .edit => |text_transform| try self.buffer.edit(self.selections, text_transform),
                .undo => for (0..times) |_| {
                    if (self.buffer.history.position == 0) break;
                    try self.buffer.undo();
                },
                .redo => for (0..times) |_| {
                    if (self.buffer.history.position == self.buffer.history.entries.items.len) break;
                    try self.buffer.redo();
                },
            },
            .selections => |selection_transform| self.buffer.select(self.selections, switch (selection_transform) {
                .move => |m| .{
                    .move = .{
                        .motion = switch (m.motion) {
                            // Every motion that takes a count takes it as `usize`.
                            inline else => |n, tag| if (@TypeOf(n) == usize)
                                @unionInit(Motion, @tagName(tag), n *| times)
                            else
                                m.motion,
                        },
                        .extend = m.extend,
                    },
                },
                .select_lines => |n| .{ .select_lines = n *| times },
                else => selection_transform,
            }),
            .view => |view_action| switch (view_action) {
                .enter_mode => |mode| self.enterMode(mode),
                .checkpoint => if (self.mode == .insert) {
                    self.buffer.endStep(self.selections);
                    self.buffer.beginStep(self.selections);
                },
            },
        }
    }

    /// Insert mode is one undo step: entering it opens one, leaving closes it.
    fn enterMode(self: *View, mode: Mode) void {
        if (self.mode == mode) return;
        if (self.mode == .insert) self.buffer.endStep(self.selections);
        if (mode == .insert) self.buffer.beginStep(self.selections);
        self.mode = mode;
    }

    fn clearPending(self: *View) void {
        self.count = null;
        self.prefix = null;
    }
};

/// Press keys written as text: characters stand for themselves, and
/// `<esc>`, `<ret>`, `<bs>`, `<tab>`, `<left>`, `<right>`, `<home>`, `<end>`,
/// `<C-x>` and `<A-x>` for the other keys.
fn press(view: *View, keys: []const u8) !void {
    var index: usize = 0;
    while (index < keys.len) {
        if (keys[index] == '<') {
            const close = std.mem.indexOfScalarPos(u8, keys, index, '>').?;
            const name = keys[index + 1 .. close];
            index = close + 1;
            const key: Key = if (std.mem.startsWith(u8, name, "C-"))
                .ctrlChar(name[2])
            else if (std.mem.startsWith(u8, name, "A-"))
                .altChar(name[2])
            else if (std.mem.eql(u8, name, "esc"))
                .{ .code = .escape }
            else if (std.mem.eql(u8, name, "ret"))
                .{ .code = .enter }
            else if (std.mem.eql(u8, name, "bs"))
                .{ .code = .backspace }
            else if (std.mem.eql(u8, name, "tab"))
                .{ .code = .tab }
            else if (std.mem.eql(u8, name, "left"))
                .{ .code = .left }
            else if (std.mem.eql(u8, name, "right"))
                .{ .code = .right }
            else if (std.mem.eql(u8, name, "home"))
                .{ .code = .home }
            else if (std.mem.eql(u8, name, "end"))
                .{ .code = .end }
            else
                unreachable;
            try view.handle(key);
        } else {
            const len = try std.unicode.utf8ByteSequenceLength(keys[index]);
            try view.handle(.char(try std.unicode.utf8Decode(keys[index .. index + len])));
            index += len;
        }
    }
}

fn expectText(buffer: *const Buffer, expected: []const u8) !void {
    const doc = &buffer.document;
    const text = try doc.slice(.{ .start = 0, .end = doc.len() }, std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

fn expectSelections(view: *const View, expected: []const Selection) !void {
    try std.testing.expectEqualSlices(Selection, expected, view.selectionSet().items.items);
}

test "View moves with counts and prefixes" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "  abcdef\nxy", null);
    defer buffer.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default);
    defer view.deinit();

    try press(&view, "3l");
    try expectSelections(&view, &.{.{ .anchor = 3, .head = 4 }});
    try press(&view, "gs");
    try expectSelections(&view, &.{.{ .anchor = 2, .head = 3 }});
    try press(&view, "gl");
    try expectSelections(&view, &.{.{ .anchor = 7, .head = 8 }});
    try press(&view, "gh");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 1 }});
    try press(&view, "<end>");
    try expectSelections(&view, &.{.{ .anchor = 7, .head = 8 }});
    try press(&view, "<home><right>");
    try expectSelections(&view, &.{.{ .anchor = 1, .head = 2 }});
    // A count stops at the end of the text; `h` multiplies too, here back
    // onto the line break.
    try press(&view, "12lh2h");
    try expectSelections(&view, &.{.{ .anchor = 8, .head = 9 }});
    // Line motions ignore a count.
    try press(&view, "5gh");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 1 }});
}

test "View cancels a count or prefix on an unbound key" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abcdef", null);
    defer buffer.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default);
    defer view.deinit();

    // `g` then an unbound key: nothing happens, and `l` moves one.
    try press(&view, "gzl");
    try expectSelections(&view, &.{.{ .anchor = 1, .head = 2 }});
    // A count then Esc, or an unbound key: the next move is one.
    try press(&view, "3<esc>l");
    try expectSelections(&view, &.{.{ .anchor = 2, .head = 3 }});
    try press(&view, "3zl");
    try expectSelections(&view, &.{.{ .anchor = 3, .head = 4 }});
    // `0` doesn't start a count, but continues one.
    try press(&view, "0l");
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 5 }});
    try press(&view, "10h");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 1 }});
    try std.testing.expectEqual(null, view.count);
    try std.testing.expectEqual(null, view.prefix);
}

test "View extends in select mode" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abcdef", null);
    defer buffer.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default);
    defer view.deinit();

    try press(&view, "vll");
    try std.testing.expectEqual(Mode.select, view.mode);
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 3 }});
    try press(&view, "gl");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 6 }});
    // `v` leaves select mode; the next move collapses the selection.
    try press(&view, "vh");
    try std.testing.expectEqual(Mode.normal, view.mode);
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 5 }});
    try press(&view, "vh<esc>");
    try std.testing.expectEqual(Mode.normal, view.mode);
    try expectSelections(&view, &.{.{ .anchor = 5, .head = 3 }});
}

test "View deletes in normal and select mode" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abcdef", null);
    defer buffer.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default);
    defer view.deinit();

    try press(&view, "d");
    try expectText(&buffer, "bcdef");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 1 }});
    // In select mode, `d` deletes and returns to normal.
    try press(&view, "vld");
    try expectText(&buffer, "def");
    try std.testing.expectEqual(Mode.normal, view.mode);
}

test "View makes each insert session one undo step" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "x", null);
    defer buffer.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default);
    defer view.deinit();

    try press(&view, "ihello<esc>");
    try std.testing.expectEqual(Mode.normal, view.mode);
    try expectText(&buffer, "hellox");
    try expectSelections(&view, &.{.{ .anchor = 5, .head = 6 }});
    try press(&view, "u");
    try expectText(&buffer, "x");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 1 }});
    try press(&view, "U");
    try expectText(&buffer, "hellox");

    // Two sessions are two steps; a count repeats undo.
    try press(&view, "iab<esc>");
    try expectText(&buffer, "helloabx");
    try press(&view, "u");
    try expectText(&buffer, "hellox");
    try press(&view, "U2u");
    try expectText(&buffer, "x");
    // Undo with nothing left stops.
    try press(&view, "9u");
    try expectText(&buffer, "x");
    try press(&view, "9U");
    try expectText(&buffer, "helloabx");
}

test "View checkpoints an insert session with Ctrl-s" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "x", null);
    defer buffer.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default);
    defer view.deinit();

    try press(&view, "iab<C-s>cd<esc>");
    try expectText(&buffer, "abcdx");
    try press(&view, "u");
    try expectText(&buffer, "abx");
    try press(&view, "u");
    try expectText(&buffer, "x");
}

test "View changes a selection as one undo step" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "abc", null);
    defer buffer.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 2 }, &keymap.default);
    defer view.deinit();

    try press(&view, "cxy");
    try std.testing.expectEqual(Mode.insert, view.mode);
    try expectText(&buffer, "xyc");
    try press(&view, "<esc>u");
    try expectText(&buffer, "abc");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 2 }});
}

test "View types special keys and any character in insert mode" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "x", null);
    defer buffer.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default);
    defer view.deinit();

    // Digits and keys bound in normal mode are typed.
    try press(&view, "i3dé<ret><tab>ab<bs>");
    try expectText(&buffer, "3dé\n\tax");
    // Arrows move in insert mode; Ctrl and Alt characters aren't typed.
    try press(&view, "<left><C-q>z");
    try expectText(&buffer, "3dé\n\tzax");
    try view.handle(.{ .code = .{ .char = 'q' }, .alt = true });
    try expectText(&buffer, "3dé\n\tzax");
}

test "View splits an insert session where another set edits" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "x-", null);
    defer buffer.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default);
    defer view.deinit();
    const agent = try buffer.addSelectionSet(.{ .anchor = 1, .head = 2 });

    try press(&view, "iab");
    try buffer.edit(agent, .insert("Z"));
    try press(&view, "cd<esc>");
    try expectText(&buffer, "abcdxZ-");
    try press(&view, "u");
    try expectText(&buffer, "abxZ-");
    try press(&view, "u");
    try expectText(&buffer, "abx-");
    try press(&view, "u");
    try expectText(&buffer, "x-");
}

test "View selects words and lines" {
    const gpa = std.testing.allocator;
    // Spaces at 3 and 7, LF at 13.
    var buffer = try Buffer.init(gpa, "one two three\nfour", null);
    defer buffer.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default);
    defer view.deinit();

    try press(&view, "w");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 4 }});
    try press(&view, "<esc>gh2w");
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 8 }});
    try press(&view, "<A-;>");
    try expectSelections(&view, &.{.{ .anchor = 8, .head = 4 }});
    try press(&view, ";");
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 5 }});
    // Select mode extends by words.
    try press(&view, "vww<esc>");
    try expectSelections(&view, &.{.{ .anchor = 4, .head = 13 }});
    try press(&view, "xd");
    try expectText(&buffer, "four");
    try press(&view, "%d");
    try expectText(&buffer, "");
    try expectSelections(&view, &.{.point(0)});
}

test "View multiplies line selection by a count" {
    const gpa = std.testing.allocator;
    var buffer = try Buffer.init(gpa, "a\nb\nc", null);
    defer buffer.deinit();
    var view = try View.init(&buffer, .{ .anchor = 0, .head = 1 }, &keymap.default);
    defer view.deinit();
    try press(&view, "2x");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 4 }});
    try press(&view, "x");
    try expectSelections(&view, &.{.{ .anchor = 0, .head = 5 }});
}
