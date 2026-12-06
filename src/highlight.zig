const std = @import("std");
const Range = @import("document.zig").Range;

/// A highlight name shared by every language and theme. The tags are the
/// standard highlight capture names from nvim-treesitter's CONTRIBUTING.md at
/// commit d3b72927d068ca6d30a7e2abf2eea660a14414a9, plus `punctuation`,
/// `markup` and `diff`, the parents that list lacks.
pub const HighlightId = enum(u8) {
    variable,
    @"variable.builtin",
    @"variable.parameter",
    @"variable.parameter.builtin",
    @"variable.member",
    constant,
    @"constant.builtin",
    @"constant.macro",
    module,
    @"module.builtin",
    label,

    string,
    @"string.documentation",
    @"string.regexp",
    @"string.escape",
    @"string.special",
    @"string.special.symbol",
    @"string.special.url",
    @"string.special.path",
    character,
    @"character.special",
    boolean,
    number,
    @"number.float",

    type,
    @"type.builtin",
    @"type.definition",
    attribute,
    @"attribute.builtin",
    property,

    function,
    @"function.builtin",
    @"function.call",
    @"function.macro",
    @"function.method",
    @"function.method.call",
    constructor,
    operator,

    keyword,
    @"keyword.coroutine",
    @"keyword.function",
    @"keyword.operator",
    @"keyword.import",
    @"keyword.type",
    @"keyword.modifier",
    @"keyword.repeat",
    @"keyword.return",
    @"keyword.debug",
    @"keyword.exception",
    @"keyword.conditional",
    @"keyword.conditional.ternary",
    @"keyword.directive",
    @"keyword.directive.define",

    punctuation,
    @"punctuation.delimiter",
    @"punctuation.bracket",
    @"punctuation.special",

    comment,
    @"comment.documentation",
    @"comment.error",
    @"comment.warning",
    @"comment.todo",
    @"comment.note",

    markup,
    @"markup.strong",
    @"markup.italic",
    @"markup.strikethrough",
    @"markup.underline",
    @"markup.heading",
    @"markup.heading.1",
    @"markup.heading.2",
    @"markup.heading.3",
    @"markup.heading.4",
    @"markup.heading.5",
    @"markup.heading.6",
    @"markup.quote",
    @"markup.math",
    @"markup.link",
    @"markup.link.label",
    @"markup.link.url",
    @"markup.raw",
    @"markup.raw.block",
    @"markup.list",
    @"markup.list.checked",
    @"markup.list.unchecked",
    diff,
    @"diff.plus",
    @"diff.minus",
    @"diff.delta",
    tag,
    @"tag.builtin",
    @"tag.attribute",
    @"tag.delimiter",

    /// The id with the last dotted segment removed, or null for a name
    /// without a dot.
    pub fn parent(id: HighlightId) ?HighlightId {
        const name = @tagName(id);
        const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
        // The comptime check below guarantees the parent exists.
        return std.meta.stringToEnum(HighlightId, name[0..dot]).?;
    }

    /// The id for the longest dotted prefix of a query capture name that
    /// names an id, or null when no prefix does.
    pub fn fromCaptureName(name: []const u8) ?HighlightId {
        var prefix = name;
        while (true) {
            if (std.meta.stringToEnum(HighlightId, prefix)) |id| return id;
            const dot = std.mem.lastIndexOfScalar(u8, prefix, '.') orelse return null;
            prefix = prefix[0..dot];
        }
    }

    comptime {
        @setEvalBranchQuota(1_000_000);
        for (std.enums.values(HighlightId)) |id| {
            const name = @tagName(id);
            if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
                if (std.meta.stringToEnum(HighlightId, name[0..dot]) == null) {
                    @compileError("highlight id '" ++ name ++ "' has no parent id '" ++ name[0..dot] ++ "'");
                }
            }
        }
    }
};

/// One highlighted byte range.
pub const Highlight = struct {
    range: Range,
    id: HighlightId,
};

test "HighlightId maps capture names to their longest known dotted prefix" {
    try std.testing.expectEqual(@as(?HighlightId, .keyword), HighlightId.fromCaptureName("keyword.storage"));
    try std.testing.expectEqual(@as(?HighlightId, .@"function.method.call"), HighlightId.fromCaptureName("function.method.call.x"));
    try std.testing.expectEqual(@as(?HighlightId, null), HighlightId.fromCaptureName("spell"));
}

test "HighlightId parent drops the last dotted segment" {
    try std.testing.expectEqual(@as(?HighlightId, .punctuation), HighlightId.parent(.@"punctuation.bracket"));
    try std.testing.expectEqual(@as(?HighlightId, null), HighlightId.parent(.variable));
}
