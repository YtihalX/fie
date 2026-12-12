const std = @import("std");

/// A key press, as a frontend reports it.
pub const Key = struct {
    code: Code,
    ctrl: bool = false,
    alt: bool = false,
    /// Only for keys without a character: an uppercase character already
    /// says shift.
    shift: bool = false,

    pub const Code = union(enum) {
        /// A Unicode scalar value, never a surrogate.
        char: u21,
        escape,
        enter,
        backspace,
        tab,
        left,
        right,
        up,
        down,
        home,
        end,
    };

    pub fn char(c: u21) Key {
        return .{ .code = .{ .char = c } };
    }

    pub fn ctrlChar(c: u21) Key {
        return .{ .code = .{ .char = c }, .ctrl = true };
    }

    pub fn altChar(c: u21) Key {
        return .{ .code = .{ .char = c }, .alt = true };
    }

    pub fn eql(a: Key, b: Key) bool {
        return std.meta.eql(a, b);
    }
};
