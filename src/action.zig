const transform = @import("transform.zig");
const TextTransform = transform.TextTransform;
const SelectionTransform = transform.SelectionTransform;
const Mode = @import("view.zig").Mode;

/// What a key, a command palette entry or an agent asks fie to do, tagged by
/// the target that carries it out. Each target's owner handles its own
/// kind; today that is `View`, which owns a selection set in a buffer.
pub const Action = union(enum) {
    /// The buffer, at the view's selection set.
    buffer: BufferAction,
    /// The view's selection set.
    selections: SelectionTransform,
    /// The view.
    view: ViewAction,
};

pub const BufferAction = union(enum) {
    edit: TextTransform,
    undo,
    redo,
};

pub const ViewAction = union(enum) {
    enter_mode: Mode,
    /// In insert mode, end the undo step and start another.
    checkpoint,
};
