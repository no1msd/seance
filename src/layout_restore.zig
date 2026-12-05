//! Close-history layout restoration — pure placement logic.
//!
//! The bug this exists to avoid: columns 1 2 3, close 1, undo. The recorded
//! column *index* is 0, but after the close the live column at index 0 is 2,
//! so the old code merged the revived pane into 2 as a second stacked panel
//! ("1 under 2") instead of re-creating a column to the left of 2.
//!
//! Indices alone cannot distinguish "this column still exists, merge the
//! panel back into it" from "this whole column is gone, insert a new column
//! here". The snapshot therefore has to carry a small amount of layout
//! context: the stable pane ids of every column at close time, in order, plus
//! the closed column/panel position.
//!
//! Resolution rules:
//!   - If another panel from the closed column is still live, the column
//!     survived (or was moved): merge back into that live column. The panel
//!     slot is found by anchoring to the nearest surviving panel above/below
//!     (or before/after in tabbed order), so vertical stacks and tab order
//!     are restored too.
//!   - Otherwise the whole column is gone: insert a new column immediately
//!     after the nearest surviving column to its left, else immediately
//!     before the nearest surviving column to its right, else fall back to
//!     the recorded index clamped to the live strip.
//!
//! Ids are pane UUIDs: they survive the close/undo cycle (and the session
//! file round-trip), unlike runtime group/pane ids.

const std = @import("std");

pub const Column = struct {
    /// Stable identities of the panels in this column, in display order
    /// (top-to-bottom when stacked, tab order when tabbed). At close time
    /// this includes the panel being closed.
    ids: []const []const u8,
};

pub const Snapshot = struct {
    /// Every live column at close time, left to right.
    columns: []const Column,
    /// Column that held the panel being closed.
    closed_col: usize,
    /// Panel index within `closed_col`.
    closed_panel: usize,
};

pub const Placement = union(enum) {
    /// The closed panel's column still exists; insert the panel at `panel`
    /// inside live column `column`.
    existing_column: struct { column: usize, panel: usize },
    /// The whole column went away; build a new column at `index` in the live
    /// strip.
    new_column: usize,
};

/// Resolve where a revived panel belongs in the current live layout.
pub fn resolve(snapshot: Snapshot, live: []const Column) Placement {
    // Empty/degenerate snapshots can only fall back to the recorded index.
    if (snapshot.closed_col >= snapshot.columns.len) {
        return .{ .new_column = @min(snapshot.closed_col, live.len) };
    }

    const closed = snapshot.columns[snapshot.closed_col];

    // Did another panel of the closed column survive? If so, that live
    // column is still the home column (it may have shifted position).
    var survivor: ?usize = null;
    for (closed.ids, 0..) |id, i| {
        if (i == snapshot.closed_panel) continue;
        if (findColumnContaining(live, id)) |live_col| {
            survivor = live_col;
            break;
        }
    }

    if (survivor) |live_col| {
        return .{ .existing_column = .{
            .column = live_col,
            .panel = panelSlot(closed, snapshot.closed_panel, live[live_col]),
        } };
    }

    return .{ .new_column = newColumnIndex(snapshot, live) };
}

/// Insertion index for a panel merged back into a surviving column.
fn panelSlot(closed: Column, closed_panel: usize, live: Column) usize {
    // Prefer the closest surviving panel *above* (or before) the closed one,
    // then the closest below (or after), so interleaved closes keep order.
    var i = closed_panel;
    while (i > 0) {
        i -= 1;
        if (indexOf(live.ids, closed.ids[i])) |live_i| return live_i + 1;
    }

    var j = closed_panel + 1;
    while (j < closed.ids.len) : (j += 1) {
        if (indexOf(live.ids, closed.ids[j])) |live_i| return live_i;
    }

    return @min(closed_panel, live.ids.len);
}

/// Insertion index for a re-created column, anchored to surviving neighbors.
fn newColumnIndex(snapshot: Snapshot, live: []const Column) usize {
    // Nearest surviving column to the left in the old layout.
    var l = snapshot.closed_col;
    while (l > 0) {
        l -= 1;
        if (matchingLiveColumn(snapshot.columns[l], live)) |live_col| {
            return live_col + 1;
        }
    }

    // Otherwise nearest surviving column to the right.
    var r = snapshot.closed_col + 1;
    while (r < snapshot.columns.len) : (r += 1) {
        if (matchingLiveColumn(snapshot.columns[r], live)) |live_col| {
            return live_col;
        }
    }

    return @min(snapshot.closed_col, live.len);
}

fn matchingLiveColumn(old: Column, live: []const Column) ?usize {
    for (old.ids) |id| {
        if (findColumnContaining(live, id)) |live_col| return live_col;
    }
    return null;
}

fn findColumnContaining(live: []const Column, id: []const u8) ?usize {
    for (live, 0..) |col, i| {
        if (indexOf(col.ids, id) != null) return i;
    }
    return null;
}

fn indexOf(ids: []const []const u8, needle: []const u8) ?usize {
    for (ids, 0..) |id, i| {
        if (std.mem.eql(u8, id, needle)) return i;
    }
    return null;
}

// ── Tests ───────────────────────────────────────────────────────────────

const testing = std.testing;

const cols_123 = [_]Column{
    .{ .ids = &.{"1"} },
    .{ .ids = &.{"2"} },
    .{ .ids = &.{"3"} },
};

fn expectNew(snapshot: Snapshot, live: []const Column, want_index: usize) !void {
    switch (resolve(snapshot, live)) {
        .new_column => |index| try testing.expectEqual(want_index, index),
        .existing_column => return error.TestUnexpectedResult,
    }
}

fn expectExisting(snapshot: Snapshot, live: []const Column, want_col: usize, want_panel: usize) !void {
    switch (resolve(snapshot, live)) {
        .existing_column => |p| {
            try testing.expectEqual(want_col, p.column);
            try testing.expectEqual(want_panel, p.panel);
        },
        .new_column => return error.TestUnexpectedResult,
    }
}

test "horizontal: close left column, undo re-creates it on the left edge" {
    const live = [_]Column{
        .{ .ids = &.{"2"} },
        .{ .ids = &.{"3"} },
    };
    try expectNew(.{ .columns = &cols_123, .closed_col = 0, .closed_panel = 0 }, &live, 0);
}

test "horizontal: close middle column, undo restores original order" {
    const live = [_]Column{
        .{ .ids = &.{"1"} },
        .{ .ids = &.{"3"} },
    };
    try expectNew(.{ .columns = &cols_123, .closed_col = 1, .closed_panel = 0 }, &live, 1);
}

test "horizontal: close right column, undo appends on the right" {
    const live = [_]Column{
        .{ .ids = &.{"1"} },
        .{ .ids = &.{"2"} },
    };
    try expectNew(.{ .columns = &cols_123, .closed_col = 2, .closed_panel = 0 }, &live, 2);
}

test "horizontal: anchor to the left neighbor after other columns were added" {
    // Close 1, then split a new column 4 on the far left. Undo should still
    // put 1 immediately before its old right neighbor 2, not at the edge.
    const live = [_]Column{
        .{ .ids = &.{"4"} },
        .{ .ids = &.{"2"} },
        .{ .ids = &.{"3"} },
    };
    try expectNew(.{ .columns = &cols_123, .closed_col = 0, .closed_panel = 0 }, &live, 1);
}

test "horizontal: anchor to the right neighbor when the left one is gone" {
    // Close 2, then close 1. Undo 2: only the right neighbor 3 survives.
    const live = [_]Column{
        .{ .ids = &.{"3"} },
    };
    try expectNew(.{ .columns = &cols_123, .closed_col = 1, .closed_panel = 0 }, &live, 0);
}

test "horizontal: LIFO undo of two closed columns rebuilds 1 2 3" {
    const snap_close_3 = [_]Column{
        .{ .ids = &.{"2"} },
        .{ .ids = &.{"3"} },
    };
    const live_after_close_3 = [_]Column{
        .{ .ids = &.{"2"} },
    };
    try expectNew(.{ .columns = &snap_close_3, .closed_col = 1, .closed_panel = 0 }, &live_after_close_3, 1);

    // After undoing 3 the layout is 2 3 again, so undo 1 sees both anchors.
    const live_after_undo_3 = [_]Column{
        .{ .ids = &.{"2"} },
        .{ .ids = &.{"3"} },
    };
    try expectNew(.{ .columns = &cols_123, .closed_col = 0, .closed_panel = 0 }, &live_after_undo_3, 0);
}

test "horizontal: fall back to recorded index when no anchor survives" {
    const live = [_]Column{
        .{ .ids = &.{"x"} },
        .{ .ids = &.{"y"} },
    };
    try expectNew(.{ .columns = &cols_123, .closed_col = 2, .closed_panel = 0 }, &live, 2);
}

test "stacked: close middle panel, undo restores its vertical slot" {
    const snap = [_]Column{
        .{ .ids = &.{ "1", "2", "3" } },
    };
    const live = [_]Column{
        .{ .ids = &.{ "1", "3" } },
    };
    try expectExisting(.{ .columns = &snap, .closed_col = 0, .closed_panel = 1 }, &live, 0, 1);
}

test "stacked: close top panel, undo puts it back above" {
    const snap = [_]Column{
        .{ .ids = &.{ "1", "2", "3" } },
    };
    const live = [_]Column{
        .{ .ids = &.{ "2", "3" } },
    };
    try expectExisting(.{ .columns = &snap, .closed_col = 0, .closed_panel = 0 }, &live, 0, 0);
}

test "stacked: close bottom panel, undo puts it back below" {
    const snap = [_]Column{
        .{ .ids = &.{ "1", "2", "3" } },
    };
    const live = [_]Column{
        .{ .ids = &.{ "1", "2" } },
    };
    try expectExisting(.{ .columns = &snap, .closed_col = 0, .closed_panel = 2 }, &live, 0, 2);
}

test "tabbed: undoing a closed tab preserves tab order" {
    const snap = [_]Column{
        .{ .ids = &.{ "a", "b", "c" } },
        .{ .ids = &.{"d"} },
    };
    const live = [_]Column{
        .{ .ids = &.{ "a", "c" } },
        .{ .ids = &.{"d"} },
    };
    try expectExisting(.{ .columns = &snap, .closed_col = 0, .closed_panel = 1 }, &live, 0, 1);
}

test "stacked column survives even when several panels were closed" {
    const snap = [_]Column{
        .{ .ids = &.{ "1", "2", "3", "4" } },
    };
    const live = [_]Column{
        .{ .ids = &.{ "1", "4" } },
    };
    // 3 sits between 1 (survives) and 4 (survives): restore above 4.
    try expectExisting(.{ .columns = &snap, .closed_col = 0, .closed_panel = 2 }, &live, 0, 1);
}

test "stacked: a surviving column that moved still receives its panel back" {
    // Close 1 from column [1,2]; a new column 4 was later added to its left.
    // The column still exists (2), just at a different live index.
    const snap = [_]Column{
        .{ .ids = &.{ "1", "2" } },
        .{ .ids = &.{"3"} },
    };
    const live = [_]Column{
        .{ .ids = &.{"4"} },
        .{ .ids = &.{"2"} },
        .{ .ids = &.{"3"} },
    };
    try expectExisting(.{ .columns = &snap, .closed_col = 0, .closed_panel = 0 }, &live, 1, 0);
}
