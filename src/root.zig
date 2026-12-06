pub const rope = @import("rope.zig");
pub const document = @import("document.zig");
pub const highlight = @import("highlight.zig");
pub const syntax = @import("syntax.zig");
const std = @import("std");

test {
    _ = rope;
    _ = document;
    _ = highlight;
    _ = syntax;
}
