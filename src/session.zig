const std = @import("std");
const io = @import("io.zig");
const c = @import("c.zig").c;
const ErrorBuf = @import("error_buf.zig").ErrorBuf;
const Pane = @import("pane.zig").Pane;
const Panel = @import("panel.zig").Panel;
const PaneGroup = @import("pane_group.zig").PaneGroup;
const Workspace = @import("workspace.zig").Workspace;
const uuid = @import("uuid.zig");
const Allocator = std.mem.Allocator;

pub const MAX_SCROLLBACK_LINES: usize = 4000;
pub const MAX_SCROLLBACK_CHARS: usize = 400_000;
pub const AUTOSAVE_INTERVAL_SECS: u32 = 8;
pub const SESSION_VERSION: u32 = 1;

var load_error: ErrorBuf("Session restore error (details too long)") = .{};

pub fn getLoadError() ?[*:0]const u8 {
    return load_error.get();
}

pub fn clearLoadError() void {
    load_error.clear();
}

pub fn getSessionPath(buf: []u8) ?[]const u8 {
    const home = io.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.config/seance/session.json", .{home}) catch null;
}

// ── Save (multi-window) ──────────────────────────────────────────────

pub fn saveAll(wm: anytype, include_scrollback: bool) void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = getSessionPath(&path_buf) orelse {
        std.log.warn("session: cannot save — session path unavailable", .{});
        return;
    };

    const alloc = wm.allocator;
    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(alloc);

    writeMultiWindowJson(&json_buf, alloc, wm, include_scrollback) catch |e| {
        std.log.warn("session: failed to serialize session: {s}", .{@errorName(e)});
        return;
    };

    // Ensure directory exists
    if (std.fs.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(io.get(), dir) catch |e| {
            std.log.warn("session: failed to create session dir: {s}", .{@errorName(e)});
        };
    }

    const file = std.Io.Dir.cwd().createFile(io.get(), path, .{}) catch |e| {
        std.log.warn("session: failed to create session file: {s}", .{@errorName(e)});
        return;
    };
    file.writeStreamingAll(io.get(), json_buf.items) catch |e| {
        std.log.warn("session: failed to write session file: {s}", .{@errorName(e)});
        file.close(io.get());
        return;
    };
    file.close(io.get());
}

fn writeMultiWindowJson(buf: *std.ArrayList(u8), alloc: Allocator, wm: anytype, include_scrollback: bool) !void {
    var output: std.Io.Writer.Allocating = .fromArrayList(alloc, buf);
    defer buf.* = output.toArrayList();
    const w = &output.writer;
    try w.writeAll("{");
    try writeKvInt(w, "version", SESSION_VERSION, true);
    try writeKvInt(w, "created_at", @intCast(io.timestamp()), false);
    try w.writeAll(",\"windows\":[");

    for (wm.windows.items, 0..) |state, i| {
        if (i > 0) try w.writeByte(',');
        try writeWindowJson(w, state, include_scrollback);
    }

    try w.writeAll("]}");
}

/// Serialize one window to an owned JSON object string (close history).
pub fn captureWindowJson(alloc: Allocator, state: anytype, include_scrollback: bool) ?[]u8 {
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    writeWindowJson(&output.writer, state, include_scrollback) catch return null;
    return output.toOwnedSlice() catch null;
}

/// Serialize one workspace to an owned JSON object string (close history).
pub fn captureWorkspaceJson(alloc: Allocator, ws: *Workspace) ?[]u8 {
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    writeWorkspace(&output.writer, ws, false) catch return null;
    return output.toOwnedSlice() catch null;
}

/// Close-history snapshot for a batch of doomed terminal panels plus the
/// layout context they lived in:
/// `{"col_width":..,"col_layout_mode":..,"layout":[[uuid,..],..],
///   "col_index":N,"panel_index":M,"panels":[..]}`.
/// `layout` is the whole workspace's ordered pane UUIDs per column, the
/// anchor undo uses to put the panel/column back where it was. Pass
/// `col_width` <= 0 when the column context is unknown.
pub fn captureColumnSnapshot(alloc: Allocator, ws: *Workspace, col_width: f64, col_tabbed: bool, doomed: []const Panel) ?[]u8 {
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    const w = &output.writer;
    w.writeAll("{") catch return null;
    writeKvFloat(w, "col_width", col_width, true) catch return null;
    if (col_width > 0) {
        writeKvStr(w, "col_layout_mode", if (col_tabbed) "tabbed" else "stacked", false) catch return null;
    }

    const pos = doomedPosition(ws, doomed);
    writeLayoutAnchors(w, ws) catch return null;
    w.print(",\"col_index\":{d},\"panel_index\":{d}", .{ pos.col_index, pos.panel_index }) catch return null;

    w.writeAll(",\"panels\":[") catch return null;
    var first = true;
    for (doomed) |panel| {
        if (!first) {
            w.writeByte(',') catch return null;
        }
        first = false;
        writePanel(w, panel, false) catch return null;
    }
    w.writeAll("]}") catch return null;
    return output.toOwnedSlice() catch null;
}

fn writeLayoutAnchors(w: anytype, ws: *Workspace) !void {
    try w.writeAll(",\"layout\":[");
    var first_col = true;
    for (ws.columns.items) |*col| {
        if (col.closing) continue;
        if (!first_col) try w.writeByte(',');
        first_col = false;
        try w.writeByte('[');
        var first_id = true;
        for (col.groups.items) |grp| {
            for (grp.panels.items) |panel| {
                const pane = panel.asTerminal() orelse continue;
                if (pane.pane_uuid[0] == 0) continue;
                if (!first_id) try w.writeByte(',');
                first_id = false;
                try w.writeByte('"');
                try w.writeAll(pane.pane_uuid[0..]);
                try w.writeByte('"');
            }
        }
        try w.writeByte(']');
    }
    try w.writeByte(']');
}

const DoomedPosition = struct { col_index: usize = 0, panel_index: usize = 0 };

/// Locate the first doomed panel in the live workspace layout. Batches are
/// always confined to one column by the close paths; the first match gives
/// the column and the insertion slot around which the batch is restored.
fn doomedPosition(ws: *Workspace, doomed: []const Panel) DoomedPosition {
    var live_col: usize = 0;
    for (ws.columns.items) |*col| {
        if (col.closing) continue;
        var panel_index: usize = 0;
        for (col.groups.items) |grp| {
            for (grp.panels.items) |panel| {
                const pane = panel.asTerminal() orelse continue;
                for (doomed) |d| {
                    const dp = d.asTerminal() orelse continue;
                    if (dp.id == pane.id) {
                        return .{ .col_index = live_col, .panel_index = panel_index };
                    }
                }
                panel_index += 1;
            }
        }
        live_col += 1;
    }
    return .{};
}

fn writeWindowJson(w: anytype, state: anytype, include_scrollback: bool) !void {
    try w.writeAll("{");
    try writeKvBool(w, "sidebar_visible", state.sidebar_visible, true);
    try writeKvInt(w, "active_workspace", @intCast(state.active_workspace), false);

    // Save window dimensions
    const gtk_w: *c.GtkWidget = state.gtk_window;
    try writeKvInt(w, "width", @intCast(c.gtk_widget_get_width(gtk_w)), false);
    try writeKvInt(w, "height", @intCast(c.gtk_widget_get_height(gtk_w)), false);

    try w.writeAll(",\"workspaces\":[");
    for (state.workspaces.items, 0..) |ws, i| {
        if (i > 0) try w.writeByte(',');
        try writeWorkspace(w, ws, include_scrollback);
    }
    try w.writeAll("]}");
}

fn writeWorkspace(w: anytype, ws: *Workspace, include_scrollback: bool) !void {
    try w.writeAll("{");
    try writeKvStr(w, "title", ws.getTitle(), true);
    if (ws.title_is_custom) {
        try writeKvStr(w, "custom_title", ws.getTitle(), false);
    } else {
        try writeKvNull(w, "custom_title", false);
    }
    if (ws.getCustomColor()) |color| {
        try writeKvStr(w, "custom_color", color, false);
    } else {
        try writeKvNull(w, "custom_color", false);
    }
    try writeKvBool(w, "is_pinned", ws.is_pinned, false);
    try writeKvInt(w, "port_ordinal", @intCast(ws.port_ordinal), false);
    if (ws.tab_uuid[0] == 0) uuid.generate(&ws.tab_uuid);
    try writeKvStr(w, "tab_uuid", ws.tab_uuid[0..], false);
    try writeKvFloat(w, "camera", ws.camera, false);
    try w.writeAll(",\"layout\":");
    try writeLayout(w, ws, include_scrollback);
    try w.writeByte('}');
}

fn writeLayout(w: anytype, ws: *Workspace, include_scrollback: bool) !void {
    try w.writeAll("{\"type\":\"columns\"");
    try writeKvInt(w, "focused_column", @intCast(ws.focused_column), false);
    try w.writeAll(",\"columns\":[");
    for (ws.columns.items, 0..) |col, ci| {
        if (ci > 0) try w.writeByte(',');
        try w.writeAll("{");
        try writeKvFloat(w, "width", col.target_width, true);
        if (col.layout_mode == .tabbed) {
            try writeKvStr(w, "layout_mode", "tabbed", false);
        }
        try w.writeAll(",\"groups\":[");
        for (col.groups.items, 0..) |grp, gi| {
            if (gi > 0) try w.writeByte(',');
            try writeGroup(w, grp, include_scrollback);
        }
        try w.writeAll("]}");
    }
    try w.writeAll("]}");
}

fn writeKvFloat(w: anytype, key: []const u8, val: f64, first: bool) !void {
    if (!first) try w.writeByte(',');
    try w.writeByte('"');
    try w.writeAll(key);
    try w.writeAll("\":");
    try w.print("{d:.4}", .{val});
}

fn writeGroup(w: anytype, grp: *PaneGroup, include_scrollback: bool) !void {
    try w.writeAll("{");
    try writeKvInt(w, "active_panel", @intCast(grp.active_panel), true);
    try w.writeAll(",\"panels\":[");
    for (grp.panels.items, 0..) |panel, i| {
        if (i > 0) try w.writeByte(',');
        try writePanel(w, panel, include_scrollback);
    }
    try w.writeAll("]}");
}

fn writePanel(w: anytype, panel: Panel, include_scrollback: bool) !void {
    switch (panel) {
        .terminal => |pane| {
            try w.writeAll("{\"type\":\"terminal\"");
            if (pane.getCwd()) |cwd_val| {
                try writeKvStr(w, "cwd", cwd_val, false);
            } else {
                try writeKvNull(w, "cwd", false);
            }
            if (pane.pane_uuid[0] == 0) uuid.generate(&pane.pane_uuid);
            try writeKvStr(w, "pane_uuid", pane.pane_uuid[0..], false);
            if (pane.custom_title_len > 0) {
                try writeKvStr(w, "custom_title", pane.custom_title[0..pane.custom_title_len], false);
            }
            if (pane.height_weight != 1.0) {
                try writeKvFloat(w, "height_weight", pane.height_weight, false);
            }
            if (include_scrollback) {
                try writeScrollback(w, pane);
            } else {
                try writeKvNull(w, "scrollback", false);
            }
            try w.writeByte('}');
        },
    }
}

fn writeScrollback(w: anytype, pane: *Pane) !void {
    const surface = pane.surface orelse {
        try writeKvNull(w, "scrollback", false);
        return;
    };

    const bridge = @import("ghostty_bridge.zig");

    // Export scrollback with palette-indexed colors (not resolved to RGB)
    // so that theme changes after restore update the colors correctly.
    // Ghostty writes to a temp file and calls writeClipboardCb with the
    // path. We read the path from the bridge's captured_clipboard
    // (bypasses GDK which fails on Wayland).
    bridge.captured_clipboard_len = 0;
    const action = "write_screen_file:copy,vt_indexed";
    const ok = c.ghostty_surface_binding_action(surface, action, action.len);

    if (!ok or bridge.captured_clipboard_len == 0) {
        try writeKvNull(w, "scrollback", false);
        return;
    }

    const file_path = bridge.captured_clipboard[0..bridge.captured_clipboard_len];

    if (file_path.len == 0 or file_path[0] != '/') {
        try writeKvNull(w, "scrollback", false);
        return;
    }

    // Read the VT-formatted scrollback content from the temp file
    const file = std.Io.Dir.openFileAbsolute(io.get(), file_path, .{}) catch {
        try writeKvNull(w, "scrollback", false);
        return;
    };
    defer {
        file.close(io.get());
        std.Io.Dir.deleteFileAbsolute(io.get(), file_path) catch {};
    }

    const max_read = MAX_SCROLLBACK_CHARS + 64 * 1024;
    const read_buf = std.heap.page_allocator.alloc(u8, max_read) catch {
        try writeKvNull(w, "scrollback", false);
        return;
    };
    defer std.heap.page_allocator.free(read_buf);
    const n = io.readAll(file, read_buf) catch {
        try writeKvNull(w, "scrollback", false);
        return;
    };

    if (n == 0) {
        try writeKvNull(w, "scrollback", false);
        return;
    }

    const full_text = read_buf[0..n];
    const text = truncateScrollback(full_text);

    if (text.len == 0) {
        try writeKvNull(w, "scrollback", false);
        return;
    }

    try writeKvStr(w, "scrollback", text, false);
}

fn truncateScrollback(text: []const u8) []const u8 {
    var t = text;
    if (t.len > MAX_SCROLLBACK_CHARS) {
        t = t[t.len - MAX_SCROLLBACK_CHARS ..];
    }
    var line_count: usize = 0;
    var i = t.len;
    while (i > 0) {
        i -= 1;
        if (t[i] == '\n') {
            line_count += 1;
            if (line_count >= MAX_SCROLLBACK_LINES) {
                t = t[i + 1 ..];
                break;
            }
        }
    }
    // Ensure truncation didn't land inside an ANSI escape sequence
    return ansiSafeTruncationStart(t);
}

/// If `text` starts inside an ANSI escape sequence (ESC [ ... final_byte),
/// advance past it so replay doesn't emit a broken partial sequence.
fn ansiSafeTruncationStart(text: []const u8) []const u8 {
    if (text.len == 0) return text;

    // Fast path: if first byte is ESC, we're at a sequence boundary (OK)
    // or at the start of one (also OK — it'll be complete or we skip it).
    if (text[0] == 0x1b) return text;

    // Detect mid-CSI: if truncation landed inside a CSI sequence
    // (ESC [ params... intermediates... final_byte), the text will start
    // with parameter bytes (0x30-0x3F) and/or intermediate bytes (0x20-0x2F)
    // followed by a final byte (0x40-0x7E), without a preceding ESC [.
    // Scan forward through the expected CSI structure to find the final byte.
    var j: usize = 0;

    // Skip parameter bytes (0x30-0x3F): digits 0-9, : ; < = > ?
    while (j < text.len and j < 64) : (j += 1) {
        if (text[j] < 0x30 or text[j] > 0x3F) break;
    }
    // Skip intermediate bytes (0x20-0x2F): space through /
    while (j < text.len and j < 64) : (j += 1) {
        if (text[j] < 0x20 or text[j] > 0x2F) break;
    }
    // If we consumed at least one byte and hit a final byte, we were
    // mid-CSI — advance past the final byte.
    if (j > 0 and j < text.len and text[j] >= 0x40 and text[j] <= 0x7E) {
        return text[j + 1 ..];
    }

    // Fallback: scan forward for ESC before a newline (handles other
    // partial sequences like OSC). May skip up to 64 bytes of visible
    // text — acceptable for scrollback replay at a truncation boundary.
    j = 0;
    while (j < text.len and j < 64) : (j += 1) {
        if (text[j] == 0x1b) return text[j..];
        if (text[j] == '\n') break;
    }

    return text;
}

// ── Scrollback replay file helpers ────────────────────────────────────

var replay_dir_path: [std.fs.max_path_bytes]u8 = undefined;
var replay_dir_path_len: usize = 0;
var replay_file_counter: u32 = 0;

/// Ensure the temp directory for scrollback replay files exists.
/// Returns the directory path, or null on failure.
fn ensureReplayDir() ?[]const u8 {
    if (replay_dir_path_len > 0) return replay_dir_path[0..replay_dir_path_len];

    const pid = std.c.getpid();
    const config_mod = @import("config.zig");
    const runtime_dir = config_mod.runtimeDir();

    const len = std.fmt.bufPrint(&replay_dir_path, "{s}/seance-scrollback-{d}", .{ runtime_dir, pid }) catch return null;

    replay_dir_path_len = len.len;

    std.Io.Dir.cwd().createDirPath(io.get(), len) catch return null;
    return len;
}

/// Write scrollback text to a temp file and set the path on the pane.
fn setScrollbackOnPane(pane: *Pane, scrollback: []const u8) void {
    if (scrollback.len == 0) return;
    const dir_path = ensureReplayDir() orelse return;

    // Ghostty's VT export prepends OSC 10/11/12 sequences that set the
    // terminal's fg/bg/cursor color to hardcoded RGB values from the
    // theme that was active at export time.  These override the config
    // defaults and prevent live theme changes from taking effect.
    // Strip them so the terminal uses whatever theme is currently active.
    const data = skipLeadingOscColors(scrollback);

    replay_file_counter += 1;
    var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file_path = std.fmt.bufPrint(&file_path_buf, "{s}/pane-{d}.txt", .{ dir_path, replay_file_counter }) catch return;

    const file = std.Io.Dir.cwd().createFile(io.get(), file_path, .{}) catch |e| {
        std.log.warn("session: failed to create scrollback replay file: {s}", .{@errorName(e)});
        return;
    };
    // Wrap with SGR resets: leading reset clears partial style state from
    // truncation, trailing reset prevents scrollback styles leaking into prompt.
    file.writeStreamingAll(io.get(), "\x1b[0m") catch |e| {
        std.log.warn("session: failed to write scrollback replay data: {s}", .{@errorName(e)});
        file.close(io.get());
        return;
    };
    file.writeStreamingAll(io.get(), data) catch |e| {
        std.log.warn("session: failed to write scrollback replay data: {s}", .{@errorName(e)});
        file.close(io.get());
        return;
    };
    file.writeStreamingAll(io.get(), "\x1b[0m") catch |e| {
        std.log.warn("session: failed to write scrollback replay data: {s}", .{@errorName(e)});
        file.close(io.get());
        return;
    };
    file.close(io.get());

    if (file_path.len >= pane.replay_scrollback_path.len) return;
    @memcpy(pane.replay_scrollback_path[0..file_path.len], file_path);
    pane.replay_scrollback_path[file_path.len] = 0;
}

/// Remove the replay temp directory and all files in it.
pub fn cleanupReplayDir() void {
    if (replay_dir_path_len == 0) return;
    const path = replay_dir_path[0..replay_dir_path_len];

    var dir = std.Io.Dir.cwd().openDir(io.get(), path, .{ .iterate = true }) catch return;
    defer dir.close(io.get());
    var iter = dir.iterate();
    while (iter.next(io.get()) catch null) |entry| {
        dir.deleteFile(io.get(), entry.name) catch {};
    }
    std.Io.Dir.cwd().deleteDir(io.get(), path) catch {};
    replay_dir_path_len = 0;
}

/// Clean stale replay dirs left by crashed instances.
pub fn cleanupStaleReplayDirs() void {
    // Scan the runtime directory for dirs matching the prefix and
    // remove those whose PID is no longer alive.
    const config_mod = @import("config.zig");
    const parent_dir_path = config_mod.runtimeDir();

    var dir = std.Io.Dir.cwd().openDir(io.get(), parent_dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io.get());
    var iter = dir.iterate();
    while (iter.next(io.get()) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, "seance-scrollback-")) {
            const pid_str = entry.name["seance-scrollback-".len..];
            const pid = std.fmt.parseInt(i32, pid_str, 10) catch continue;
            // kill(pid, 0) returns 0 if process exists; returns negative errno otherwise.
            // ESRCH (-3) means no such process. EPERM means it exists but we can't signal it.
            std.posix.kill(pid, @enumFromInt(0)) catch |err| switch (err) {
                error.ProcessNotFound => removeReplayDirEntries(dir, entry.name),
                else => {},
            };
        }
    }
}

fn removeReplayDirEntries(parent: std.Io.Dir, name: []const u8) void {
    var stale_dir = parent.openDir(io.get(), name, .{ .iterate = true }) catch return;
    defer stale_dir.close(io.get());
    var stale_iter = stale_dir.iterate();
    while (stale_iter.next(io.get()) catch null) |f| {
        stale_dir.deleteFile(io.get(), f.name) catch {};
    }
    parent.deleteDir(io.get(), name) catch {};
}

// ── JSON helpers ──────────────────────────────────────────────────────

fn writeKvStr(w: anytype, key: []const u8, val: []const u8, first: bool) !void {
    if (!first) try w.writeByte(',');
    try w.writeByte('"');
    try w.writeAll(key);
    try w.writeAll("\":\"");
    try writeJsonEscaped(w, val);
    try w.writeByte('"');
}

fn writeKvInt(w: anytype, key: []const u8, val: i64, first: bool) !void {
    if (!first) try w.writeByte(',');
    try w.writeByte('"');
    try w.writeAll(key);
    try w.writeAll("\":");
    try w.print("{d}", .{val});
}

fn writeKvBool(w: anytype, key: []const u8, val: bool, first: bool) !void {
    if (!first) try w.writeByte(',');
    try w.writeByte('"');
    try w.writeAll(key);
    try w.writeAll("\":");
    try w.writeAll(if (val) "true" else "false");
}

fn writeKvNull(w: anytype, key: []const u8, first: bool) !void {
    if (!first) try w.writeByte(',');
    try w.writeByte('"');
    try w.writeAll(key);
    try w.writeAll("\":null");
}

fn writeJsonEscaped(w: anytype, s: []const u8) !void {
    for (s) |ch| {
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (ch < 0x20) {
                    try w.print("\\u{x:0>4}", .{ch});
                } else {
                    try w.writeByte(ch);
                }
            },
        }
    }
}

// ── Restore (multi-window) ───────────────────────────────────────────

const WindowState = @import("window.zig").WindowState;
const Window = @import("window.zig");

pub fn shouldRestore() bool {
    if (io.getenv("SEANCE_DISABLE_SESSION_RESTORE")) |_| return false;
    return true;
}

/// Load and restore session into the WindowManager, creating windows as needed.
pub fn loadAndRestoreAll(wm: anytype) bool {
    load_error.clear(); // Clear previous error
    if (!shouldRestore()) return false;

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = getSessionPath(&path_buf) orelse {
        std.log.warn("session: cannot determine session path (HOME not set?)", .{});
        return false;
    };

    const alloc = wm.allocator;
    const data = std.Io.Dir.cwd().readFileAlloc(io.get(), path, alloc, .limited(10 * 1024 * 1024)) catch |e| {
        if (e != error.FileNotFound) {
            std.log.err("session: failed to read session file: {s}", .{@errorName(e)});
            load_error.set("Could not read session file: {s}", .{@errorName(e)});
        }
        return false;
    };
    defer alloc.free(data);

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch {
        std.log.err("session: JSON parse error in session file", .{});
        load_error.set("Session file is corrupted (JSON parse error)", .{});
        return false;
    };
    defer parsed.deinit();

    return restoreFromJsonAll(wm, parsed.value);
}

fn restoreFromJsonAll(wm: anytype, root: std.json.Value) bool {
    const obj = switch (root) {
        .object => |o| o,
        else => return false,
    };

    const version = jsonInt(obj, "version") orelse return false;
    if (version != SESSION_VERSION) return false;

    const win_array = switch (obj.get("windows") orelse return false) {
        .array => |a| a,
        else => return false,
    };
    if (win_array.items.len == 0) return false;

    var restored_count: usize = 0;
    for (win_array.items) |win_val| {
        if (reviveWindowJson(wm, win_val, false)) restored_count += 1;
    }

    return restored_count > 0;
}

/// Recreate a window from a saved (or close-history) window object. With
/// `force` the persisted pane/tab UUIDs are re-adopted even if this
/// process issued them before — the undo/revive case, where the previous
/// owner was destroyed and the id must survive so the shell re-attaches
/// to the SAME zmx session.
pub fn reviveWindowJson(wm: anytype, win_val: std.json.Value, force: bool) bool {
    const obj = switch (win_val) {
        .object => |o| o,
        else => return false,
    };

    const state = Window.create(wm) catch return false;
    wm.windows.append(wm.allocator, state) catch {
        state.destroyed = true;
        c.gtk_window_destroy(@as(*c.GtkWindow, @ptrCast(state.gtk_window)));
        return false;
    };
    wm.active_window = state;

    // Restore window dimensions. Ignore corrupt values so a bad session
    // file doesn't crash startup via an out-of-range @intCast.
    if (jsonInt(obj, "width")) |w| {
        if (jsonInt(obj, "height")) |h| {
            if (w > 0 and h > 0 and w <= 16384 and h <= 16384) {
                c.gtk_window_set_default_size(
                    @as(*c.GtkWindow, @ptrCast(state.gtk_window)),
                    @intCast(w),
                    @intCast(h),
                );
            }
        }
    }

    if (restoreWindowContent(state, obj, force)) {
        c.gtk_window_present(@as(*c.GtkWindow, @ptrCast(state.gtk_window)));
        return true;
    }

    // Failed to restore — remove phantom window from list.
    // Mark destroyed first so onCloseRequest won't re-enter closeWindow.
    state.destroyed = true;
    for (wm.windows.items, 0..) |w, wi| {
        if (w == state) {
            _ = wm.windows.orderedRemove(wi);
            break;
        }
    }
    c.gtk_window_destroy(@as(*c.GtkWindow, @ptrCast(state.gtk_window)));
    wm.active_window = if (wm.windows.items.len > 0) wm.windows.items[wm.windows.items.len - 1] else null;
    return false;
}

/// Close-history undo: recreate a workspace (tab) inside a live window at
/// (or nearest to) its recorded index.
pub fn reviveWorkspaceInto(state: *WindowState, ws_val: std.json.Value, index: usize) bool {
    if (!restoreWorkspace(state, ws_val, true)) return false;
    const last = state.workspaces.items.len - 1;
    const target = @min(index, last);
    if (target != last) {
        const ws = state.workspaces.items[last];
        _ = state.workspaces.orderedRemove(last);
        state.workspaces.insert(state.alloc, target, ws) catch {
            // Out of memory: at least keep the restored tab reachable.
            state.workspaces.append(state.alloc, ws) catch {};
        };
    }
    return true;
}

/// Close-history undo: re-add a doomed terminal panel to (the revived or
/// existing) group. With `adopt_first` the group's already-spawned first
/// panel (created by addColumn) is taken over instead of spawning another.
pub fn reviveTerminalPanel(group: *PaneGroup, panel_val: std.json.Value, adopt_first: bool) ?*Pane {
    const obj = switch (panel_val) {
        .object => |o| o,
        else => return null,
    };
    const panel_type = jsonStr(obj, "type") orelse return null;
    if (!std.mem.eql(u8, panel_type, "terminal")) return null;

    var panel: Panel = if (adopt_first and group.panels.items.len > 0)
        group.panels.items[0]
    else blk: {
        var panel_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = getTerminalPanelCwd(&panel_cwd_buf, obj);
        const pane = group.newPanel(cwd) catch return null;
        break :blk Panel{ .terminal = pane };
    };

    restorePaneUuid(panel, obj, true);
    restorePanelCustomTitle(group, panel, obj);
    restorePanelHeightWeight(panel, obj);
    return panel.asTerminal();
}

/// Restore workspaces, sidebar visibility, etc. into a WindowState.
fn restoreWindowContent(state: *WindowState, obj: std.json.ObjectMap, force: bool) bool {
    const ws_array = switch (obj.get("workspaces") orelse return false) {
        .array => |a| a,
        else => return false,
    };
    if (ws_array.items.len == 0) return false;

    // Restore sidebar visibility
    if (jsonBool(obj, "sidebar_visible")) |vis| {
        state.sidebar_visible = vis;
    }

    var restored_count: usize = 0;
    for (ws_array.items) |ws_val| {
        if (restoreWorkspace(state, ws_val, force)) {
            restored_count += 1;
        }
    }

    if (restored_count == 0) return false;

    // Compute next_port_ordinal from saved values. Saturating add so a
    // u32-max ordinal in the session file doesn't overflow here.
    var max_ord: u32 = 0;
    for (state.workspaces.items) |ws| {
        if (ws.port_ordinal >= max_ord) {
            max_ord = ws.port_ordinal +| 1;
        }
    }
    state.next_port_ordinal = max_ord;

    // Apply sidebar visibility to GTK widgets
    c.gtk_revealer_set_reveal_child(state.sidebar_revealer, if (state.sidebar_visible) 1 else 0);

    // Select active workspace
    const active_idx = jsonIndex(obj, "active_workspace");
    const clamped = if (state.workspaces.items.len > 0)
        @min(active_idx, state.workspaces.items.len - 1)
    else
        0;
    state.selectWorkspace(clamped);

    state.sidebar.refresh();
    state.sidebar.setActive(state.active_workspace);

    return true;
}

fn restoreWorkspace(state: *WindowState, ws_val: std.json.Value, force: bool) bool {
    const obj = switch (ws_val) {
        .object => |o| o,
        else => return false,
    };

    const layout_val = obj.get("layout") orelse return false;
    const layout_obj = switch (layout_val) {
        .object => |o| o,
        else => return false,
    };
    const type_str = jsonStr(layout_obj, "type") orelse return false;
    if (!std.mem.eql(u8, type_str, "columns")) return false;

    return restoreWorkspaceColumns(state, obj, layout_obj, force);
}

/// Restore column layout.
fn restoreWorkspaceColumns(state: *WindowState, obj: std.json.ObjectMap, layout_obj: std.json.ObjectMap, force: bool) bool {
    const Column = @import("column.zig").Column;
    const columns_array = switch (layout_obj.get("columns") orelse return false) {
        .array => |a| a,
        else => return false,
    };
    if (columns_array.items.len == 0) return false;

    // Get CWD from first group of first column
    const first_cwd = blk: {
        const first_col = switch (columns_array.items[0]) {
            .object => |o| o,
            else => break :blk @as(?[]const u8, null),
        };
        const groups = switch (first_col.get("groups") orelse break :blk @as(?[]const u8, null)) {
            .array => |a| a,
            else => break :blk @as(?[]const u8, null),
        };
        if (groups.items.len == 0) break :blk @as(?[]const u8, null);
        const grp_obj = switch (groups.items[0]) {
            .object => |o| o,
            else => break :blk @as(?[]const u8, null),
        };
        break :blk getFirstCwdFromGroupObj(grp_obj);
    };

    var cwd_buf: [Pane.cwd_cap + 1]u8 = undefined;
    const cwd_z: ?[*:0]const u8 = if (first_cwd) |cwd_s| cwdblk: {
        const len = @min(cwd_s.len, cwd_buf.len - 1);
        @memcpy(cwd_buf[0..len], cwd_s[0..len]);
        cwd_buf[len] = 0;
        break :cwdblk @ptrCast(&cwd_buf);
    } else null;

    const ws = Workspace.createForRestore(state.alloc, cwd_z) catch return false;

    var name_buf: [32]u8 = undefined;
    const name = std.fmt.bufPrintZ(&name_buf, "ws-{d}", .{ws.id}) catch "ws";
    _ = c.gtk_stack_add_named(state.content_stack, ws.container, name.ptr);
    state.workspaces.append(state.alloc, ws) catch {
        ws.destroy();
        return false;
    };

    applyWorkspaceMetadata(ws, obj, force);

    // Restore first column (already created with workspace)
    if (ws.columns.items.len > 0) {
        const first_col_obj = switch (columns_array.items[0]) {
            .object => |o| o,
            else => null,
        };
        if (first_col_obj) |co| {
            if (jsonFloat(co, "width")) |w| {
                const clamped = std.math.clamp(w, Column.min_width, Column.max_width);
                ws.columns.items[0].width = clamped;
                ws.columns.items[0].target_width = clamped;
            }
            if (jsonStr(co, "layout_mode")) |mode| {
                if (std.mem.eql(u8, mode, "tabbed")) {
                    ws.columns.items[0].layout_mode = .tabbed;
                    ws.columns.items[0].stacked_anim = 0.0;
                }
            }
            if (co.get("groups")) |groups_val| {
                const ga = switch (groups_val) {
                    .array => |a| a,
                    else => null,
                };
                if (ga) |groups| {
                    if (groups.items.len > 0) {
                        const go = switch (groups.items[0]) {
                            .object => |o| o,
                            else => null,
                        };
                        if (go) |grp_obj| {
                            restoreGroupPanels(ws.columns.items[0].groups.items[0], grp_obj, force);
                        }
                    }
                }
            }
            // addColumn always enters stacked mode; if this column was saved
            // as tabbed, move panels back into AdwTabView now.  The onTick
            // animation won't trigger exitStackedMode because stacked_anim
            // is already at the target (0.0).
            if (ws.columns.items[0].layout_mode == .tabbed) {
                ws.columns.items[0].groups.items[0].exitStackedMode();
            }
        }
    }

    // Additional columns
    for (columns_array.items[1..]) |col_val| {
        const col_obj = switch (col_val) {
            .object => |o| o,
            else => continue,
        };
        const groups = switch (col_obj.get("groups") orelse continue) {
            .array => |a| a,
            else => continue,
        };
        if (groups.items.len == 0) continue;

        const grp_obj = switch (groups.items[0]) {
            .object => |o| o,
            else => continue,
        };
        const grp_cwd = getFirstCwdFromGroupObj(grp_obj);
        var grp_cwd_buf: [Pane.cwd_cap + 1]u8 = undefined;
        const grp_cwd_z: ?[*:0]const u8 = if (grp_cwd) |s| grpblk: {
            const grplen = @min(s.len, grp_cwd_buf.len - 1);
            @memcpy(grp_cwd_buf[0..grplen], s[0..grplen]);
            grp_cwd_buf[grplen] = 0;
            break :grpblk @ptrCast(&grp_cwd_buf);
        } else null;

        const new_grp = ws.addColumn(grp_cwd_z) catch continue;

        // Set column width and layout mode
        const new_col_idx = ws.columns.items.len - 1;
        if (jsonFloat(col_obj, "width")) |w| {
            const clamped = std.math.clamp(w, Column.min_width, Column.max_width);
            ws.columns.items[new_col_idx].width = clamped;
            ws.columns.items[new_col_idx].target_width = clamped;
        }
        if (jsonStr(col_obj, "layout_mode")) |mode| {
            if (std.mem.eql(u8, mode, "tabbed")) {
                ws.columns.items[new_col_idx].layout_mode = .tabbed;
                ws.columns.items[new_col_idx].stacked_anim = 0.0;
            }
        }
        restoreGroupPanels(new_grp, grp_obj, force);
        // Same as above: exit stacked mode for tabbed columns.
        if (ws.columns.items[new_col_idx].layout_mode == .tabbed) {
            new_grp.exitStackedMode();
        }
    }

    // Restore focused column
    const focused = jsonIndex(layout_obj, "focused_column");
    ws.focused_column = @min(focused, if (ws.columns.items.len > 0) ws.columns.items.len - 1 else 0);

    // Restore camera position
    if (jsonFloat(obj, "camera")) |cam| {
        ws.camera = cam;
        ws.camera_target = cam;
    }

    return true;
}

fn getFirstCwdFromGroupObj(obj: std.json.ObjectMap) ?[]const u8 {
    const panels_array = switch (obj.get("panels") orelse return null) {
        .array => |a| a,
        else => return null,
    };
    if (panels_array.items.len == 0) return null;
    const first_panel = switch (panels_array.items[0]) {
        .object => |o| o,
        else => return null,
    };
    return jsonStr(first_panel, "cwd");
}

fn restoreGroupPanels(group: *PaneGroup, obj: std.json.ObjectMap, force: bool) void {
    const panels_array = switch (obj.get("panels") orelse return) {
        .array => |a| a,
        else => return,
    };
    if (panels_array.items.len == 0) return;

    // Restore first panel (already created with the group)
    if (group.panels.items.len > 0) {
        const first_panel_obj = switch (panels_array.items[0]) {
            .object => |o| o,
            else => null,
        };
        if (first_panel_obj) |fpo| {
            restorePaneUuid(group.panels.items[0], fpo, force);
            restorePanelScrollback(group.panels.items[0], fpo);
            restorePanelCustomTitle(group, group.panels.items[0], fpo);
            restorePanelHeightWeight(group.panels.items[0], fpo);
        }
    }

    // Restore additional panels
    for (panels_array.items[1..]) |panel_val| {
        const panel_obj = switch (panel_val) {
            .object => |o| o,
            else => continue,
        };
        const panel_type = jsonStr(panel_obj, "type") orelse continue;
        if (std.mem.eql(u8, panel_type, "terminal")) {
            var panel_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
            const cwd = getTerminalPanelCwd(&panel_cwd_buf, panel_obj);
            const pane = group.newPanel(cwd) catch continue;
            const panel = Panel{ .terminal = pane };
            restorePaneUuid(panel, panel_obj, force);
            restorePanelScrollback(panel, panel_obj);
            restorePanelCustomTitle(group, panel, panel_obj);
            restorePanelHeightWeight(panel, panel_obj);
        }
    }

    // Restore active panel
    const active = jsonIndex(obj, "active_panel");
    group.switchToPanel(@min(active, if (group.panels.items.len > 0) group.panels.items.len - 1 else 0));
}

fn applyWorkspaceMetadata(ws: *Workspace, obj: std.json.ObjectMap, force: bool) void {
    if (jsonStr(obj, "title")) |t| ws.setTitle(t);
    if (jsonStr(obj, "custom_title")) |t| ws.setCustomTitle(t);
    if (jsonStr(obj, "custom_color")) |col| ws.setCustomColor(col);
    if (jsonBool(obj, "is_pinned")) |p| {
        if (p) ws.is_pinned = true;
    }
    if (jsonInt(obj, "port_ordinal")) |ord| {
        const clamped = @min(@max(@as(i64, 0), ord), @as(i64, std.math.maxInt(u32)));
        ws.port_ordinal = @intCast(clamped);
    }
    if (jsonStr(obj, "tab_uuid")) |id| {
        if (id.len == uuid.len) {
            var candidate: [uuid.len]u8 = undefined;
            @memcpy(candidate[0..], id[0..uuid.len]);
            if (force) {
                // Revive from close history: re-adopt the closed tab's own
                // id so pane entries anchored to it keep matching.
                uuid.force(&candidate);
                ws.tab_uuid = candidate;
            } else if (uuid.claim(&candidate)) {
                // Keep the minted fresh UUID if the file smuggles a duplicate.
                ws.tab_uuid = candidate;
            }
        }
    }
}

fn restorePanelScrollback(panel: Panel, obj: std.json.ObjectMap) void {
    switch (panel) {
        .terminal => |pane| {
            const scrollback = jsonStr(obj, "scrollback") orelse return;
            if (scrollback.len == 0) return;
            setScrollbackOnPane(pane, scrollback);
        },
    }
}

fn restorePanelCustomTitle(group: *PaneGroup, panel: Panel, obj: std.json.ObjectMap) void {
    const title = jsonStr(obj, "custom_title") orelse return;
    if (title.len == 0) return;
    const pane = panel.asTerminal() orelse return;
    pane.setCustomTitle(title);
    group.updateTitleForPane(pane.id, title);
}

fn restorePanelHeightWeight(panel: Panel, obj: std.json.ObjectMap) void {
    const w = jsonFloat(obj, "height_weight") orelse return;
    const pane = panel.asTerminal() orelse return;
    pane.height_weight = std.math.clamp(w, 0.1, 10.0);
}

fn restorePaneUuid(panel: Panel, obj: std.json.ObjectMap, force: bool) void {
    const id = jsonStr(obj, "pane_uuid") orelse return;
    if (id.len != uuid.len) return;
    const pane = panel.asTerminal() orelse return;
    var candidate: [uuid.len]u8 = undefined;
    @memcpy(candidate[0..], id[0..uuid.len]);
    if (force) {
        // Revive from close history: re-adopt the closed pane's own UUID
        // so the shell re-attaches to its surviving zmx session.
        uuid.force(&candidate);
        pane.pane_uuid = candidate;
        return;
    }
    // Keep the minted fresh UUID if the file smuggles a duplicate.
    if (uuid.claim(&candidate)) pane.pane_uuid = candidate;
}

fn getTerminalPanelCwd(buf: *[std.fs.max_path_bytes]u8, obj: std.json.ObjectMap) ?[*:0]const u8 {
    const cwd = jsonStr(obj, "cwd") orelse return null;
    return getCwdZ(buf, cwd);
}

/// Convert a CWD slice to a null-terminated pointer using a caller-provided buffer.
fn getCwdZ(buf: *[std.fs.max_path_bytes]u8, cwd: []const u8) ?[*:0]const u8 {
    if (cwd.len == 0 or cwd.len >= buf.len) return null;
    @memcpy(buf[0..cwd.len], cwd);
    buf[cwd.len] = 0;
    return @ptrCast(buf);
}

// ── JSON read helpers ─────────────────────────────────────────────────

fn jsonStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

fn jsonInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .integer => |i| i,
        else => null,
    };
}

/// Read a non-negative list index from JSON. Negative or missing values yield 0;
/// values larger than i32 max are capped. Callers still clamp against list length.
fn jsonIndex(obj: std.json.ObjectMap, key: []const u8) usize {
    const v = jsonInt(obj, key) orelse return 0;
    if (v < 0) return 0;
    return @intCast(@min(v, @as(i64, std.math.maxInt(i32))));
}

fn jsonBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .bool => |b| b,
        else => null,
    };
}

fn jsonFloat(obj: std.json.ObjectMap, key: []const u8) ?f64 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

/// Skip leading OSC 10/11/12 color-setting sequences that ghostty's VT
/// export prepends.  These bake in RGB values from the export-time theme
/// and would override the terminal's configured defaults, preventing live
/// theme changes.  Returns the slice starting after the last skipped OSC.
fn skipLeadingOscColors(input: []const u8) []const u8 {
    var i: usize = 0;
    while (i < input.len) {
        // OSC starts with ESC ]
        if (i + 1 < input.len and input[i] == 0x1b and input[i + 1] == ']') {
            const osc_start = i;
            i += 2;
            // Check for OSC 10, 11, or 12 followed by ';'
            const is_color_osc = blk: {
                if (i + 2 < input.len and input[i] == '1' and (input[i + 1] == '0' or input[i + 1] == '1' or input[i + 1] == '2') and input[i + 2] == ';')
                    break :blk true;
                break :blk false;
            };
            if (!is_color_osc) return input[osc_start..];
            // Skip until ST (\x1b\\) or BEL (\x07)
            while (i < input.len) {
                if (input[i] == 0x07) {
                    i += 1;
                    break;
                }
                if (input[i] == 0x1b and i + 1 < input.len and input[i + 1] == '\\') {
                    i += 2;
                    break;
                }
                i += 1;
            }
            // Continue checking for more OSC color sequences
        } else {
            break;
        }
    }
    return input[i..];
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

// --- truncateScrollback ---

test "truncateScrollback: short text unchanged" {
    const text = "Hello\nWorld\n";
    const result = truncateScrollback(text);
    try testing.expectEqualStrings(text, result);
}

test "truncateScrollback: enforces line limit" {
    const excess = 10;
    const total_lines = MAX_SCROLLBACK_LINES + excess;
    // Build "X\n" repeated total_lines times
    var text: [total_lines * 2]u8 = undefined;
    for (0..total_lines) |i| {
        text[i * 2] = 'X';
        text[i * 2 + 1] = '\n';
    }
    const result = truncateScrollback(&text);
    var newline_count: usize = 0;
    for (result) |ch| {
        if (ch == '\n') newline_count += 1;
    }
    try testing.expect(result.len < text.len);
    try testing.expect(newline_count <= MAX_SCROLLBACK_LINES);
    // Should still be close to the limit (only trimmed `excess` lines)
    try testing.expect(newline_count >= MAX_SCROLLBACK_LINES - excess);
}

test "truncateScrollback: enforces char limit" {
    const alloc = testing.allocator;
    const size = MAX_SCROLLBACK_CHARS + 1000;
    const text = try alloc.alloc(u8, size);
    defer alloc.free(text);
    @memset(text, 'A');
    // Few newlines — line limit won't trigger
    text[size - 50] = '\n';
    const result = truncateScrollback(text);
    try testing.expect(result.len <= MAX_SCROLLBACK_CHARS);
}

test "truncateScrollback: both limits — char applied first then lines" {
    const alloc = testing.allocator;
    // Exceed char limit with many short lines
    const line = "ABCDEFGHIJ\n"; // 11 bytes per line
    const lines_needed = (MAX_SCROLLBACK_CHARS / line.len) + 100;
    const size = lines_needed * line.len;
    const text = try alloc.alloc(u8, size);
    defer alloc.free(text);
    for (0..lines_needed) |i| {
        @memcpy(text[i * line.len ..][0..line.len], line);
    }
    const result = truncateScrollback(text);
    try testing.expect(result.len <= MAX_SCROLLBACK_CHARS);
    var newline_count: usize = 0;
    for (result) |ch| {
        if (ch == '\n') newline_count += 1;
    }
    try testing.expect(newline_count <= MAX_SCROLLBACK_LINES);
}

// --- skipLeadingOscColors ---

test "skipLeadingOscColors: no OSC sequences" {
    const text = "hello world";
    try testing.expectEqualStrings(text, skipLeadingOscColors(text));
}

test "skipLeadingOscColors: strips OSC 10 (fg color)" {
    const text = "\x1b]10;rgb:dd/dd/dd\x1b\\hello";
    try testing.expectEqualStrings("hello", skipLeadingOscColors(text));
}

test "skipLeadingOscColors: strips OSC 11 (bg color)" {
    const text = "\x1b]11;rgb:10/20/40\x1b\\hello";
    try testing.expectEqualStrings("hello", skipLeadingOscColors(text));
}

test "skipLeadingOscColors: strips OSC 12 (cursor color)" {
    const text = "\x1b]12;rgb:ff/ff/00\x1b\\hello";
    try testing.expectEqualStrings("hello", skipLeadingOscColors(text));
}

test "skipLeadingOscColors: strips multiple OSC color sequences" {
    const text = "\x1b]10;rgb:dd/dd/dd\x1b\\\x1b]11;rgb:10/20/40\x1b\\content";
    try testing.expectEqualStrings("content", skipLeadingOscColors(text));
}

test "skipLeadingOscColors: strips BEL-terminated OSC" {
    const text = "\x1b]10;rgb:dd/dd/dd\x07hello";
    try testing.expectEqualStrings("hello", skipLeadingOscColors(text));
}

test "skipLeadingOscColors: preserves non-color OSC (e.g. title)" {
    const text = "\x1b]0;my title\x1b\\hello";
    try testing.expectEqualStrings(text, skipLeadingOscColors(text));
}

test "skipLeadingOscColors: preserves OSC after non-OSC content" {
    const text = "x\x1b]10;rgb:dd/dd/dd\x1b\\hello";
    try testing.expectEqualStrings(text, skipLeadingOscColors(text));
}

test "skipLeadingOscColors: realistic ghostty VT export header" {
    const text = "\x1b]10;rgb:dd/dd/dd\x1b\\\x1b]11;rgb:10/20/40\x1b\\\r\n\x1b[0m\x1b[1m\x1b[38;5;6m~\x1b[0m";
    try testing.expectEqualStrings("\r\n\x1b[0m\x1b[1m\x1b[38;5;6m~\x1b[0m", skipLeadingOscColors(text));
}

test "skipLeadingOscColors: empty input" {
    try testing.expectEqualStrings("", skipLeadingOscColors(""));
}

test "skipLeadingOscColors: unterminated OSC is consumed" {
    const text = "\x1b]10;rgb:dd/dd/dd";
    try testing.expectEqualStrings("", skipLeadingOscColors(text));
}

// --- ansiSafeTruncationStart ---

test "ansiSafeTruncationStart: empty text" {
    const result = ansiSafeTruncationStart("");
    try testing.expectEqual(@as(usize, 0), result.len);
}

test "ansiSafeTruncationStart: starts with ESC is unchanged" {
    const text = "\x1b[31mHello";
    const result = ansiSafeTruncationStart(text);
    try testing.expectEqualStrings(text, result);
}

test "ansiSafeTruncationStart: mid-CSI skips past final byte" {
    // Simulates truncation landing after ESC[ in "\x1b[31;1mHello"
    const text = "31;1mHello";
    const result = ansiSafeTruncationStart(text);
    try testing.expectEqualStrings("Hello", result);
}

test "ansiSafeTruncationStart: mid-CSI with intermediate bytes" {
    // CSI with intermediate byte: e.g. cursor style ESC[0 q
    // Truncation lands at "0 qText"
    const text = "0 qText";
    const result = ansiSafeTruncationStart(text);
    try testing.expectEqualStrings("Text", result);
}

test "ansiSafeTruncationStart: normal text unchanged" {
    const text = "Hello World";
    const result = ansiSafeTruncationStart(text);
    try testing.expectEqualStrings(text, result);
}

test "ansiSafeTruncationStart: text with nearby ESC skips to it" {
    const text = "ab\x1b[32mGreen";
    const result = ansiSafeTruncationStart(text);
    try testing.expectEqualStrings("\x1b[32mGreen", result);
}

test "ansiSafeTruncationStart: newline before ESC stops fallback scan" {
    // Fallback scan stops at newline, so text is returned as-is
    const text = "ab\ncd\x1b[0m";
    const result = ansiSafeTruncationStart(text);
    try testing.expectEqualStrings(text, result);
}

// --- writeJsonEscaped ---

test "writeJsonEscaped: normal text passthrough" {
    var buf: [256]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try writeJsonEscaped(&fbs, "hello world");
    try testing.expectEqualStrings("hello world", fbs.buffered());
}

test "writeJsonEscaped: quotes and backslashes" {
    var buf: [256]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try writeJsonEscaped(&fbs, "say \"hello\" \\ there");
    try testing.expectEqualStrings("say \\\"hello\\\" \\\\ there", fbs.buffered());
}

test "writeJsonEscaped: named control characters" {
    var buf: [256]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try writeJsonEscaped(&fbs, "a\nb\tc\rd");
    try testing.expectEqualStrings("a\\nb\\tc\\rd", fbs.buffered());
}

test "writeJsonEscaped: other control characters use unicode escape" {
    var buf: [256]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try writeJsonEscaped(&fbs, "\x01\x1f");
    try testing.expectEqualStrings("\\u0001\\u001f", fbs.buffered());
}

test "writeJsonEscaped: round trip with JSON parser" {
    const alloc = testing.allocator;
    const original = "line1\nline2\ttab\r\n\"quoted\" and \\backslash\x01";

    var buf: [1024]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    const w = &fbs;
    try w.writeByte('"');
    try writeJsonEscaped(w, original);
    try w.writeByte('"');

    const json_str = fbs.buffered();
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_str, .{});
    defer parsed.deinit();

    switch (parsed.value) {
        .string => |s| try testing.expectEqualStrings(original, s),
        else => return error.TestUnexpectedResult,
    }
}

test "writeJsonEscaped: NUL character" {
    var buf: [64]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try writeJsonEscaped(&fbs, "\x00");
    try testing.expectEqualStrings("\\u0000", fbs.buffered());
}
