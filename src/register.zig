const std = @import("std");
const Allocator = std.mem.Allocator;

/// Named lists of text values: yank writes one value per selection, and
/// paste reads them back. `"` is the default register; `_` discards what is
/// written to it and reads as empty.
pub const Registers = struct {
    gpa: Allocator,
    values: std.AutoHashMapUnmanaged(u21, [][]u8) = .empty,

    pub const default: u21 = '"';
    pub const discard: u21 = '_';

    pub fn init(gpa: Allocator) Registers {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Registers) void {
        var each = self.values.valueIterator();
        while (each.next()) |values| freeValues(self.gpa, values.*);
        self.values.deinit(self.gpa);
        self.* = undefined;
    }

    /// Replace register `name`'s values with `values`, taking them and the
    /// slice holding them, all allocated with `gpa`. On error the caller
    /// keeps them and the register is unchanged.
    pub fn put(self: *Registers, name: u21, values: [][]u8) Allocator.Error!void {
        if (name == discard) return freeValues(self.gpa, values);
        const entry = try self.values.getOrPut(self.gpa, name);
        if (entry.found_existing) freeValues(self.gpa, entry.value_ptr.*);
        entry.value_ptr.* = values;
    }

    /// Register `name`'s values, valid until it is written again; empty
    /// when nothing was written to it.
    pub fn get(self: *const Registers, name: u21) []const []const u8 {
        if (name == discard) return &.{};
        return self.values.get(name) orelse &.{};
    }
};

fn freeValues(gpa: Allocator, values: [][]u8) void {
    for (values) |value| gpa.free(value);
    gpa.free(values);
}

/// Put copies of `texts` in register `name`.
fn putCopies(registers: *Registers, name: u21, texts: []const []const u8) !void {
    const gpa = registers.gpa;
    const values = try gpa.alloc([]u8, texts.len);
    var made: usize = 0;
    errdefer {
        for (values[0..made]) |value| gpa.free(value);
        gpa.free(values);
    }
    for (texts) |text| {
        values[made] = try gpa.dupe(u8, text);
        made += 1;
    }
    try registers.put(name, values);
}

test "Registers replace, read and discard values" {
    const gpa = std.testing.allocator;
    var registers: Registers = .init(gpa);
    defer registers.deinit();
    try std.testing.expectEqual(0, registers.get(Registers.default).len);

    try putCopies(&registers, 'a', &.{ "one", "two" });
    try putCopies(&registers, 'a', &.{"three"});
    const a = registers.get('a');
    try std.testing.expectEqual(1, a.len);
    try std.testing.expectEqualStrings("three", a[0]);
    try std.testing.expectEqual(0, registers.get(Registers.default).len);

    // `_` frees what it is given and stays empty.
    try putCopies(&registers, Registers.discard, &.{"gone"});
    try std.testing.expectEqual(0, registers.get(Registers.discard).len);
}

test "Registers keep their values when a put fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn put(gpa: Allocator) !void {
            var registers: Registers = .init(gpa);
            defer registers.deinit();
            try putCopies(&registers, 'a', &.{"old"});
            putCopies(&registers, 'b', &.{"new"}) catch |err| {
                try std.testing.expectEqualStrings("old", registers.get('a')[0]);
                try std.testing.expectEqual(0, registers.get('b').len);
                return err;
            };
            try std.testing.expectEqualStrings("new", registers.get('b')[0]);
        }
    }.put, .{});
}
