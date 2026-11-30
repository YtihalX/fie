const std = @import("std");

const ChunkSize = 1024;

const Slot = union {
    node: Node,
    next: ?*Slot,
};

const VariableList = struct {
    data: []Slot,
    head: ?*Slot,
    capacity: usize,
    alloc: std.mem.Allocator,
    const Self = @This();

    pub fn init(capacity: usize, alloc: std.mem.Allocator) !Self {
        const list = try alloc.create([capacity]Slot);
        for (0..capacity) |i| {
            list[i].next = &list[i + 1];
        }
        list[capacity - 1].next = null;
        return .{
            .data = list,
            .head = &list[0],
            .capacity = capacity,
            .alloc = alloc,
        };
    }

    pub fn deinit(self: *Self) void {
        self.alloc.destroy(self.data);
    }

    pub fn acquire(self: *Self) !?*Slot {
        if (self.head) |slot| {
            self.head = slot.next;
            return slot;
        } else {
            const tmp = try self.alloc.realloc(self.data, self.capacity * 2);
            for (1..self.capacity) |i| {
                tmp[i].next = &tmp[i + 1];
            }
            tmp[self.capacity - 1].next = null;
            self.head = &tmp[1];
            return tmp[0];
        }
    }

    pub fn release(self: *Self, slot: *Slot) void {
        slot.* = .{ .next = self.head };
        self.head = slot;
    }
};

pub const TextBuffer = struct {
    root: *Node,
    vl: *VariableList,
    cursor: usize,
    alloc: std.mem.Allocator,

    const Self = @This();

    pub fn init(initial_text: []const u8, alloc: std.mem.Allocator) !Self {
        const vl = VariableList.init(64, alloc);
        const first_chunk = @min(initial_text.len, ChunkSize);
        var root = try Node.initLeaf(vl, initial_text[0..first_chunk]);
        errdefer root.deinit(vl);

        if (initial_text.len > first_chunk) {
            root = try Node.insert(
                alloc,
                root,
                first_chunk,
                initial_text[first_chunk..],
            );
        }

        return Self{
            .root = root,
            .cursor = 0,
            .alloc = alloc,
        };
    }

    pub fn deinit(self: *Self) void {
        self.root.deinit(self.alloc);
        self.vl.deinit();
    }

    pub fn length(self: *const Self) usize {
        return self.root.summary().bytes;
    }

    pub fn lineCount(self: *const Self) usize {
        return self.root.summary().lines + 1;
    }

    pub fn insert(self: *Self, ch: u8) !void {
        const single = [1]u8{ch};
        self.root = try Node.insert(self.alloc, self.root, self.cursor, &single);
        self.cursor += 1;
    }

    pub fn insertSlice(self: *Self, text: []const u8) !void {
        self.root = try Node.insert(self.alloc, self.root, self.cursor, text);
        self.cursor += text.len;
    }

    pub fn deleteBackward(self: *Self) !void {
        if (self.cursor == 0) return;
        self.root = try Node.deleteRange(
            self.alloc,
            self.root,
            self.cursor - 1,
            self.cursor,
        );
        self.cursor -= 1;
    }

    pub fn deleteForward(self: *Self) !void {
        if (self.cursor >= self.length()) return;
        self.root = try Node.deleteRange(
            self.alloc,
            self.root,
            self.cursor,
            self.cursor + 1,
        );
    }

    pub fn moveCursor(self: *Self, pos: usize) void {
        self.cursor = @min(pos, self.length());
    }

    pub fn moveCursorRel(self: *Self, rel: isize) void {
        self.cursor = @min(self.cursor +| rel, self.length());
    }
};

pub const Summary = struct {
    bytes: usize = 0,
    lines: usize = 0,

    pub fn add(a: Summary, b: Summary) Summary {
        return .{
            .bytes = a.bytes + b.bytes,
            .lines = a.lines + b.lines,
        };
    }
};

pub const Node = union(enum) {
    internal: Internal,
    leaf: Leaf,

    pub const Internal = struct {
        left: *Node,
        right: *Node,
        left_summary: Summary,
        total_summary: Summary,
        height: u8,
    };

    pub const Leaf = struct {
        buf: [ChunkSize]u8 = undefined,
        len: u16 = 0,
        lines: u16 = 0,

        pub fn slice(self: *const Leaf) []const u8 {
            return self.buf[0..self.len];
        }
    };

    pub const SplitResult = struct {
        left: ?*Node,
        right: ?*Node,
    };

    fn initLeaf(vl: *VariableList, data: []const u8) !*Node {
        std.debug.assert(data.len <= ChunkSize);
        const node = try vl.acquire();
        node.* = .{ .leaf = .{} };
        @memcpy(node.leaf.buf[0..data.len], data);
        node.leaf.len = @intCast(data.len);
        node.leaf.lines = @intCast(std.mem.count(u8, data, "\n"));
        return node;
    }

    fn clearLeaf(node: *Node) *Node {
        node.leaf.len = 0;
        node.leaf.lines = 0;
        return node;
    }

    fn initInternal(vl: VariableList, left: *Node, right: *Node) !*Node {
        const node = try vl.acquire();
        node.* = .{
            .internal = .{
                .left = left,
                .right = right,
                .left_summary = .{},
                .total_summary = .{},
                .height = 0,
            },
        };
        node.update();
        return node;
    }

    pub fn deinit(self: *Node, vl: *VariableList) void {
        switch (self.*) {
            .leaf => {},
            .internal => |in| {
                in.left.deinit(vl);
                in.right.deinit(vl);
            },
        }
        vl.release(.{ .node = self });
    }

    pub fn summary(self: *const Node) Summary {
        return switch (self.*) {
            .internal => |in| in.total_summary,
            .leaf => |lf| .{ .bytes = lf.len, .lines = lf.lines },
        };
    }

    pub fn height(self: *const Node) u8 {
        return switch (self.*) {
            .leaf => 1,
            .internal => |in| in.height,
        };
    }

    pub fn balanceFactor(self: *const Node) i16 {
        return switch (self.*) {
            .leaf => 0,
            .internal => |in| @as(i16, in.left.height()) - @as(i16, in.right.height()),
        };
    }

    pub fn update(self: *Node) void {
        switch (self.*) {
            .leaf => {},
            .internal => |*in| {
                const l_sum = in.left.summary();
                const r_sum = in.right.summary();
                in.left_summary = l_sum;
                in.total_summary = Summary.add(l_sum, r_sum);
                in.height = 1 + @max(in.left.height(), in.right.height());
            },
        }
    }

    pub fn byteAt(self: *const Node, index: usize) u8 {
        var curr = self;
        var rem = index;
        while (true) {
            switch (curr.*) {
                .leaf => |*lf| return lf.buf[rem],
                .internal => |in| {
                    if (rem < in.left_summary.bytes) {
                        curr = in.left;
                    } else {
                        rem -= in.left_summary.bytes;
                        curr = in.right;
                    }
                },
            }
        }
    }

    // AVL Tree Rebalancing

    fn rotateRight(y: *Node) *Node {
        const x = y.internal.left;
        const t2 = x.internal.right;

        x.internal.right = y;
        y.internal.left = t2;

        y.update();
        x.update();
        return x;
    }

    fn rotateLeft(x: *Node) *Node {
        const y = x.internal.right;
        const t2 = y.internal.left;

        y.internal.left = x;
        x.internal.right = t2;

        x.update();
        y.update();
        return y;
    }

    pub fn rebalance(node: *Node) *Node {
        node.update();
        const bf = node.balanceFactor();

        if (bf > 1) {
            if (node.internal.left.balanceFactor() < 0) {
                node.internal.left = rotateLeft(node.internal.left);
            }
            return rotateRight(node);
        }
        if (bf < -1) {
            if (node.internal.right.balanceFactor() > 0) {
                node.internal.right = rotateRight(node.internal.right);
            }
            return rotateLeft(node);
        }
        return node;
    }

    // Concat & Split

    pub fn concat(vl: VariableList, left_opt: ?*Node, right_opt: ?*Node) !?*Node {
        if (left_opt == null) return right_opt;
        if (right_opt == null) return left_opt;

        const left = left_opt.?;
        const right = right_opt.?;

        if (left.* == .leaf and right.* == .leaf) {
            const total_len = @as(usize, left.leaf.len) + @as(usize, right.leaf.len);
            if (total_len <= ChunkSize) {
                @memcpy(
                    left.leaf.buf[left.leaf.len..total_len],
                    right.leaf.slice(),
                );
                left.leaf.len = @intCast(total_len);
                left.leaf.lines += right.leaf.lines;
                vl.release(.{ .node = right });
                return left;
            }
        }

        const hl = left.height();
        const hr = right.height();

        if (hl > hr + 1) {
            left.internal.right = (try concat(vl, left.internal.right, right)).?;
            return rebalance(left);
        } else if (hr > hl + 1) {
            right.internal.left = (try concat(vl, left, right.internal.left)).?;
            return rebalance(right);
        } else {
            return try initInternal(vl, left, right);
        }
    }

    pub fn split(vl: VariableList, node: *Node, index: usize) !SplitResult {
        const total = node.summary().bytes;
        if (index == 0) return .{ .left = null, .right = node };
        if (index >= total) return .{ .left = node, .right = null };

        switch (node.*) {
            .leaf => |*lf| {
                const right_slice = lf.buf[index..lf.len];
                const right_leaf = try initLeaf(vl, right_slice);

                lf.len = @intCast(index);
                lf.lines = @intCast(std.mem.count(u8, lf.buf[0..index], "\n"));
                return .{ .left = node, .right = right_leaf };
            },
            .internal => |in| {
                const left_bytes = in.left_summary.bytes;
                const left_child = in.left;
                const right_child = in.right;

                if (index == left_bytes) {
                    vl.release(.{ .node = node });
                    return .{ .left = left_child, .right = right_child };
                } else if (index < left_bytes) {
                    const sub = try split(vl, left_child, index);
                    const new_right = try concat(vl, sub.right, right_child);
                    vl.release(.{ .node = node });
                    return .{ .left = sub.left, .right = new_right };
                } else {
                    const sub = try split(vl, right_child, index - left_bytes);
                    const new_left = try concat(vl, left_child, sub.left);
                    vl.release(.{ .node = node });
                    return .{ .left = new_left, .right = sub.right };
                }
            },
        }
    }

    // Insert & Delete

    pub fn insert(vl: VariableList, root: *Node, index: usize, text: []const u8) !*Node {
        if (text.len == 0) return root;
        const clamped = @min(index, root.summary().bytes);

        if (text.len <= ChunkSize / 2) {
            return try insertSmall(vl, root, clamped, text);
        }

        var mid: ?*Node = null;
        errdefer if (mid) |m| m.deinit(vl);

        var offset: usize = 0;
        while (offset < text.len) {
            const end = @min(offset + ChunkSize, text.len);
            const leaf = try initLeaf(vl, text[offset..end]);
            errdefer if (mid == null) leaf.deinit(vl);
            mid = try concat(vl, mid, leaf);
            offset = end;
        }

        const parts = try split(vl, root, clamped);
        const left_mid = try concat(vl, parts.left, mid);
        return (try concat(vl, left_mid, parts.right)).?;
    }

    fn insertSmall(vl: VariableList, node: *Node, index: usize, text: []const u8) !*Node {
        switch (node.*) {
            .leaf => |*lf| {
                const new_len = @as(usize, lf.len) + text.len;
                const added_lines: u16 = @intCast(std.mem.count(u8, text, "\n"));

                if (new_len <= ChunkSize) {
                    std.mem.copyBackwards(
                        u8,
                        lf.buf[index + text.len .. new_len],
                        lf.buf[index..lf.len],
                    );
                    @memcpy(lf.buf[index .. index + text.len], text);
                    lf.len = @intCast(new_len);
                    lf.lines += added_lines;
                    return node;
                }

                var tmp: [ChunkSize * 2]u8 = undefined;
                @memcpy(tmp[0..index], lf.buf[0..index]);
                @memcpy(tmp[index .. index + text.len], text);
                @memcpy(tmp[index + text.len .. new_len], lf.buf[index..lf.len]);

                const mid = new_len / 2;
                const right_leaf = try initLeaf(vl, tmp[mid..new_len]);
                errdefer right_leaf.deinit(vl);

                const new_parent = try vl.acquire();
                @memcpy(lf.buf[0..mid], tmp[0..mid]);
                lf.len = @intCast(mid);
                lf.lines = @intCast(std.mem.count(u8, tmp[0..mid], "\n"));

                new_parent.* = .{
                    .internal = .{
                        .left = node,
                        .right = right_leaf,
                        .left_summary = .{},
                        .total_summary = .{},
                        .height = 0,
                    },
                };
                new_parent.update();
                return new_parent;
            },
            .internal => |*in| {
                if (index <= in.left_summary.bytes) {
                    in.left = try insertSmall(vl, in.left, index, text);
                } else {
                    in.right = try insertSmall(vl, in.right, index - in.left_summary.bytes, text);
                }
                return rebalance(node);
            },
        }
    }

    pub fn deleteRange(vl: VariableList, root: *Node, start: usize, end: usize) !*Node {
        if (start >= end or start >= root.summary().bytes) return root;
        const clamped_end = @min(end, root.summary().bytes);

        const first_split = try split(vl, root, start);
        if (first_split.right == null) return first_split.left.?;

        const second_split = try split(vl, first_split.right.?, clamped_end - start);
        if (second_split.left) |removed| {
            removed.deinit(vl);
        }

        const merged = try concat(vl, first_split.left, second_split.right);
        return merged orelse try initLeaf(vl, "");
    }
};

test "Rope insert, split, concat, rebalance, and delete" {
    const alloc = std.testing.allocator;

    var root = try Node.initLeaf(alloc, "Hello world!");
    defer root.deinit(alloc);

    root = try Node.insert(alloc, root, 5, ", zig");
    try std.testing.expectEqual(@as(usize, 17), root.summary().bytes);
    try std.testing.expectEqual(@as(u8, 'z'), root.byteAt(7));

    var i: usize = 0;
    while (i < 150) : (i += 1) {
        root = try Node.insert(alloc, root, root.summary().bytes, "Line of text inside the rope\n");
    }

    try std.testing.expectEqual(@as(usize, 150), root.summary().lines);

    try std.testing.expect(root.height() <= 6);

    const before_len = root.summary().bytes;
    root = try Node.deleteRange(alloc, root, 5, 10);
    try std.testing.expectEqual(before_len - 5, root.summary().bytes);
}
