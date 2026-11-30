const std = @import("std");

const ChunkSize = 1024;

const Chunk = [ChunkSize]u8;
const ChunkPool = std.heap.MemoryPool(Chunk);

const Storage = struct {
    alloc: std.mem.Allocator,
    nodes: std.heap.MemoryPool(Node) = .empty,
    chunks: ChunkPool = .empty,

    fn deinit(self: *Storage) void {
        self.chunks.deinit(self.alloc);
        self.nodes.deinit(self.alloc);
    }
};

pub const TextBuffer = struct {
    root: *Node,
    storage: Storage,
    cursor: usize,

    const Self = @This();

    pub fn init(initial_text: []const u8, alloc: std.mem.Allocator) !Self {
        var storage: Storage = .{ .alloc = alloc };
        errdefer storage.deinit();
        const root = try Node.initTree(&storage, initial_text);

        return Self{
            .root = root,
            .storage = storage,
            .cursor = 0,
        };
    }

    pub fn deinit(self: *Self) void {
        self.storage.deinit();
    }

    pub fn length(self: *const Self) usize {
        return self.root.summary().bytes;
    }

    pub fn lineCount(self: *const Self) usize {
        return self.root.summary().lines + 1;
    }

    pub fn insert(self: *Self, ch: u8) !void {
        const single = [1]u8{ch};
        self.root = try Node.insert(&self.storage, self.root, self.cursor, &single);
        self.cursor += 1;
    }

    pub fn insertSlice(self: *Self, text: []const u8) !void {
        self.root = try Node.insert(&self.storage, self.root, self.cursor, text);
        self.cursor += text.len;
    }

    pub fn deleteBackward(self: *Self) !void {
        if (self.cursor == 0) return;
        self.root = try Node.deleteRange(
            &self.storage,
            self.root,
            self.cursor - 1,
            self.cursor,
        );
        self.cursor -= 1;
    }

    pub fn deleteForward(self: *Self) !void {
        if (self.cursor >= self.length()) return;
        self.root = try Node.deleteRange(
            &self.storage,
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
        if (rel >= 0) {
            self.cursor = @min(self.cursor + @as(usize, rel), self.length());
        } else {
            self.cursor = self.cursor -| @as(usize, -rel);
        }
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
        buf: *align(ChunkPool.item_alignment.toByteUnits()) Chunk,
        len: u16,
        lines: u16,

        pub fn slice(self: *const Leaf) []const u8 {
            return self.buf[0..self.len];
        }

        fn insert(self: *Leaf, index: usize, text: []const u8) void {
            const new_len = @as(usize, self.len) + text.len;
            std.mem.copyBackwards(
                u8,
                self.buf[index + text.len .. new_len],
                self.buf[index..self.len],
            );
            @memcpy(self.buf[index .. index + text.len], text);
            self.len = @intCast(new_len);
            self.lines += @intCast(std.mem.count(u8, text, "\n"));
        }
    };

    pub const SplitResult = struct {
        left: ?*Node,
        right: ?*Node,
    };

    fn initLeaf(storage: *Storage, data: []const u8) !*Node {
        std.debug.assert(data.len <= ChunkSize);
        const node = try storage.nodes.create(storage.alloc);
        errdefer storage.nodes.destroy(node);
        const buf = try storage.chunks.create(storage.alloc);
        @memcpy(buf[0..data.len], data);
        node.* = .{ .leaf = .{
            .buf = buf,
            .len = @intCast(data.len),
            .lines = @intCast(std.mem.count(u8, data, "\n")),
        } };
        return node;
    }

    fn initTree(storage: *Storage, data: []const u8) std.mem.Allocator.Error!*Node {
        if (data.len <= ChunkSize) return initLeaf(storage, data);

        const chunks = 1 + (data.len - 1) / ChunkSize;
        const mid = (chunks / 2) * ChunkSize;
        const left = try initTree(storage, data[0..mid]);
        errdefer left.deinit(storage);
        const right = try initTree(storage, data[mid..]);
        errdefer right.deinit(storage);
        const node = try storage.nodes.create(storage.alloc);
        node.setInternal(left, right);
        return node;
    }

    fn clear(self: *Node, storage: *Storage) *Node {
        var node = self;
        while (node.* == .internal) {
            const in = node.internal;
            in.right.deinit(storage);
            storage.nodes.destroy(node);
            node = in.left;
        }
        node.leaf.len = 0;
        node.leaf.lines = 0;
        return node;
    }

    fn setInternal(node: *Node, left: *Node, right: *Node) void {
        node.* = .{
            .internal = .{
                .left = left,
                .right = right,
                .left_summary = undefined,
                .total_summary = undefined,
                .height = undefined,
            },
        };
        node.update();
    }

    pub fn deinit(self: *Node, storage: *Storage) void {
        switch (self.*) {
            .leaf => |lf| storage.chunks.destroy(lf.buf),
            .internal => |in| {
                in.left.deinit(storage);
                in.right.deinit(storage);
            },
        }
        storage.nodes.destroy(self);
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
        std.debug.assert(index < self.summary().bytes);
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

    pub fn concat(storage: *Storage, left_opt: ?*Node, right_opt: ?*Node) !?*Node {
        const left = left_opt orelse return right_opt;
        const right = right_opt orelse return left;
        return try join(storage, left, right, null);
    }

    fn joinWithParent(storage: *Storage, left: *Node, right: *Node, parent: *Node) *Node {
        // A supplied parent lets the join finish without allocating.
        return join(storage, left, right, parent) catch unreachable;
    }

    fn join(
        storage: *Storage,
        left: *Node,
        right: *Node,
        parent: ?*Node,
    ) std.mem.Allocator.Error!*Node {
        if (left.* == .leaf and right.* == .leaf) {
            const total_len = @as(usize, left.leaf.len) + @as(usize, right.leaf.len);
            if (total_len <= ChunkSize) {
                @memcpy(
                    left.leaf.buf[left.leaf.len..total_len],
                    right.leaf.slice(),
                );
                left.leaf.len = @intCast(total_len);
                left.leaf.lines += right.leaf.lines;
                storage.chunks.destroy(right.leaf.buf);
                storage.nodes.destroy(right);
                if (parent) |node| storage.nodes.destroy(node);
                return left;
            }
        }

        const hl = left.height();
        const hr = right.height();

        if (hl > hr + 1) {
            left.internal.right = try join(storage, left.internal.right, right, parent);
            return rebalance(left);
        } else if (hr > hl + 1) {
            right.internal.left = try join(storage, left, right.internal.left, parent);
            return rebalance(right);
        }

        const node = parent orelse try storage.nodes.create(storage.alloc);
        node.setInternal(left, right);
        return node;
    }

    fn splitLeaf(storage: *Storage, node: *Node, index: usize) !*Node {
        const left = &node.leaf;
        const right = try initLeaf(storage, left.slice()[index..]);
        left.len = @intCast(index);
        left.lines -= right.leaf.lines;
        return right;
    }

    pub fn split(storage: *Storage, node: *Node, index: usize) std.mem.Allocator.Error!SplitResult {
        const total = node.summary().bytes;
        if (index == 0) return .{ .left = null, .right = node };
        if (index >= total) return .{ .left = node, .right = null };

        switch (node.*) {
            .leaf => return .{ .left = node, .right = try splitLeaf(storage, node, index) },
            .internal => |in| {
                const left_bytes = in.left_summary.bytes;
                const left_child = in.left;
                const right_child = in.right;

                if (index == left_bytes) {
                    storage.nodes.destroy(node);
                    return .{ .left = left_child, .right = right_child };
                } else if (index < left_bytes) {
                    const sub = try split(storage, left_child, index);
                    return .{
                        .left = sub.left,
                        .right = joinWithParent(storage, sub.right.?, right_child, node),
                    };
                } else {
                    const sub = try split(storage, right_child, index - left_bytes);
                    return .{
                        .left = joinWithParent(storage, left_child, sub.left.?, node),
                        .right = sub.right,
                    };
                }
            },
        }
    }

    // Insert & Delete

    pub fn insert(storage: *Storage, root: *Node, index: usize, text: []const u8) !*Node {
        if (text.len == 0) return root;
        const len = root.summary().bytes;
        const clamped = @min(index, len);

        if (text.len <= ChunkSize / 2) {
            return insertSmall(storage, root, clamped, text);
        }
        if (root.* == .leaf and text.len <= ChunkSize - @as(usize, root.leaf.len)) {
            root.leaf.insert(clamped, text);
            return root;
        }

        const middle = try initTree(storage, text);
        errdefer middle.deinit(storage);
        if (len == 0) {
            root.deinit(storage);
            return middle;
        }
        if (clamped == 0) return (try concat(storage, middle, root)).?;
        if (clamped == len) return (try concat(storage, root, middle)).?;

        // Reserve both joins before splitting the live tree. The split can
        // only fail before it changes the tree, when allocating a leaf.
        const left_parent = try storage.nodes.create(storage.alloc);
        errdefer storage.nodes.destroy(left_parent);
        const right_parent = try storage.nodes.create(storage.alloc);
        errdefer storage.nodes.destroy(right_parent);
        const parts = try split(storage, root, clamped);
        const left_mid = joinWithParent(storage, parts.left.?, middle, left_parent);
        return joinWithParent(storage, left_mid, parts.right.?, right_parent);
    }

    fn insertSmall(storage: *Storage, node: *Node, index: usize, text: []const u8) std.mem.Allocator.Error!*Node {
        switch (node.*) {
            .leaf => |*lf| {
                if (text.len <= ChunkSize - @as(usize, lf.len)) {
                    lf.insert(index, text);
                    return node;
                }

                const parent = try storage.nodes.create(storage.alloc);
                errdefer storage.nodes.destroy(parent);
                const mid = lf.len / 2;
                const right = try splitLeaf(storage, node, mid);
                if (index <= mid) {
                    lf.insert(index, text);
                } else {
                    right.leaf.insert(index - mid, text);
                }
                parent.setInternal(node, right);
                return parent;
            },
            .internal => |*in| {
                if (index <= in.left_summary.bytes) {
                    in.left = try insertSmall(storage, in.left, index, text);
                } else {
                    in.right = try insertSmall(storage, in.right, index - in.left_summary.bytes, text);
                }
                return rebalance(node);
            },
        }
    }

    pub fn deleteRange(storage: *Storage, root: *Node, start: usize, end: usize) std.mem.Allocator.Error!*Node {
        const len = root.summary().bytes;
        if (start >= end or start >= len) return root;
        const clamped_end = @min(end, len);
        if (start == 0 and clamped_end == len) return root.clear(storage);
        return root.deletePartial(storage, start, clamped_end).?;
    }

    fn deletePartial(node: *Node, storage: *Storage, start: usize, end: usize) ?*Node {
        if (start == 0 and end == node.summary().bytes) {
            node.deinit(storage);
            return null;
        }
        switch (node.*) {
            .leaf => |*lf| {
                const new_len = @as(usize, lf.len) - (end - start);
                lf.lines -= @intCast(std.mem.count(u8, lf.buf[start..end], "\n"));
                std.mem.copyForwards(u8, lf.buf[start..new_len], lf.buf[end..lf.len]);
                lf.len = @intCast(new_len);
                return node;
            },
            .internal => |in| {
                const left_bytes = in.left_summary.bytes;
                const left = if (start < left_bytes)
                    in.left.deletePartial(storage, start, @min(end, left_bytes))
                else
                    in.left;
                const right = if (end > left_bytes)
                    in.right.deletePartial(storage, start -| left_bytes, end - left_bytes)
                else
                    in.right;

                if (left != null and right != null) {
                    return joinWithParent(storage, left.?, right.?, node);
                }
                storage.nodes.destroy(node);
                return left orelse right;
            },
        }
    }
};

test "Rope edits preserve summaries and balance" {
    var buffer = try TextBuffer.init("Hello world!", std.testing.allocator);
    defer buffer.deinit();

    buffer.moveCursor(5);
    try buffer.insert(',');
    try buffer.insertSlice(" zig");
    try std.testing.expectEqual(@as(usize, 17), buffer.length());
    try std.testing.expectEqual(@as(u8, 'z'), buffer.root.byteAt(7));

    buffer.moveCursor(buffer.length());
    for (0..150) |_| try buffer.insertSlice("Line of text inside the rope\n");
    try std.testing.expectEqual(@as(usize, 151), buffer.lineCount());
    try std.testing.expect(buffer.root.height() <= 6);

    const before_len = buffer.length();
    buffer.moveCursor(6);
    try buffer.deleteForward();
    try buffer.deleteBackward();
    try std.testing.expectEqual(before_len - 2, buffer.length());
    try std.testing.expectEqual(@as(u8, 'z'), buffer.root.byteAt(5));
}

test "Rope preserves text across pool growth and reuses freed storage" {
    const prefix = "prefix\n";
    const suffix = "suffix";
    const original = prefix ++ suffix;
    const line = "0123456789abcdef\n";
    const repeats = 4 * ChunkSize;
    var expected: [prefix.len + line.len * repeats + suffix.len]u8 = undefined;
    const pasted = expected[prefix.len..][0 .. line.len * repeats];
    @memcpy(expected[0..prefix.len], prefix);
    for (0..repeats) |i| @memcpy(pasted[i * line.len ..][0..line.len], line);
    @memcpy(expected[expected.len - suffix.len ..], suffix);

    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var buffer = try TextBuffer.init(original, backing.allocator());
    defer buffer.deinit();

    for (0..2) |_| {
        buffer.moveCursor(prefix.len);
        try buffer.insertSlice(pasted);
        try std.testing.expectEqual(expected.len, buffer.length());
        try std.testing.expectEqual(repeats + 2, buffer.lineCount());
        for (&expected, 0..) |byte, i| try std.testing.expectEqual(byte, buffer.root.byteAt(i));

        backing.fail_index = backing.alloc_index;
        backing.resize_fail_index = backing.resize_index;
        buffer.root = try Node.deleteRange(&buffer.storage, buffer.root, prefix.len, buffer.cursor);
        try std.testing.expectEqual(original.len, buffer.length());
        for (original, 0..) |byte, i| try std.testing.expectEqual(byte, buffer.root.byteAt(i));
    }
}

test "Rope keeps its text and cursor when allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn paste(alloc: std.mem.Allocator) !void {
            const prefix = "prefix\n";
            var original: [prefix.len + ChunkSize]u8 = @splat('x');
            @memcpy(original[0..prefix.len], prefix);
            const pasted: [6 * ChunkSize]u8 = @splat('\n');
            var buffer = try TextBuffer.init(&original, alloc);
            defer buffer.deinit();

            buffer.moveCursor(prefix.len);
            buffer.insertSlice(&pasted) catch |err| {
                try std.testing.expectEqual(prefix.len, buffer.cursor);
                try std.testing.expectEqual(original.len, buffer.length());
                for (&original, 0..) |byte, i| {
                    try std.testing.expectEqual(byte, buffer.root.byteAt(i));
                }
                return err;
            };
        }
    }.paste, .{});
}
