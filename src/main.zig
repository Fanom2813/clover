//! Clover: the windows, the tray, and the wake-ups from other threads.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const paths = @import("core/paths.zig");
const theme = @import("ui/theme.zig");
const root_view = @import("ui/root.zig");
const App = @import("app.zig").App;
const speech_worker = @import("speech/worker.zig");

/// Zig reserves an alternative signal stack in every thread, for printing a
/// trace after a stack overflow. A stripped release has no names to print, so
/// it does without (the system's crash report remains).
pub const std_options: std.Options = if (builtin.strip_debug_info) .{ .signal_stack_size = null } else .{};

const Host = struct {
    ui_app: *nanoui.App,
    app: *App,
    view: root_view.Main,
    window: ?*nanoui.Window = null,
    compact: ?*nanoui.Window = null,
    tray: ?*nanoui.Tray = null,
    pending: std.atomic.Value(bool) = .init(false),
};

var host: Host = undefined;

// The app's Info.plist inside the executable, where macOS looks for it when
// there is no Clover.app around it (`zig build run`): without it, the
// microphone and speech recognition have no reason to show and refuse.
const info_plist = @embedFile("platform/Info.plist").*;
comptime {
    if (builtin.os.tag == .macos) @export(&info_plist, .{ .name = "clover_info_plist", .section = "__TEXT,__info_plist" });
}

/// From any thread: have the main thread take what is queued.
fn wake(_: *anyopaque) void {
    if (host.pending.swap(true, .acq_rel)) return;
    if (!nanoui.App.onMain(null, onMain)) host.pending.store(false, .release);
}

fn onMain(_: ?*anyopaque) callconv(.c) void {
    host.pending.store(false, .release);
    if (host.app.drain()) redraw(host.app);
}


fn redraw(_: *App) void {
    if (host.window) |w| w.redraw();
    if (host.compact) |w| w.redraw();
}

fn mainWindow() !*nanoui.Window {
    return host.ui_app.newWindow(.{
        .title = "Clover",
        .width = 1160,
        .height = 760,
        .min_width = 360,
        .min_height = 420,
        .title_bar = .hidden,
        .traffic_lights = .{ .x = 18, .y = 26 },
        .frame_autosave = "main",
        .on_close = .{ .ctx = &host, .func = onMainClose },
        .content = .{ .view = .init(&host.view, root_view.Main.view) },
    });
}

fn onMainClose(_: *anyopaque, _: *nanoui.Window) void {
    host.window = null;
    // The tray was wanted but there is none: nothing would be left to reach.
    if (host.app.cfg.value.tray and host.tray == null) host.ui_app.quit();
}

fn onCompactClose(_: *anyopaque, _: *nanoui.Window) void {
    host.compact = null;
}

fn openMain(_: *App) void {
    if (host.compact) |w| w.hide();
    if (host.window == null) host.window = mainWindow() catch return;
    host.window.?.show();
    host.window.?.focus();
}

fn onReopen(_: ?*anyopaque) void {
    openMain(host.app);
}

fn onTray(_: *anyopaque, tray: *nanoui.Tray) void {
    if (host.compact) |w| {
        if (w.isVisible()) return w.hide();
        // Clicking the icon again just after the panel lost focus to it.
        if (w.justHidden()) return;
    }
    const width = 380;
    if (host.compact == null) host.compact = host.ui_app.newWindow(.{
        .title = "Clover",
        .width = width,
        .height = 520,
        .resizable = false,
        // A menu bar popover: no frame or window buttons, and it goes away
        // when something else is clicked.
        .title_bar = .popover,
        .visible = false,
        .on_close = .{ .ctx = &host, .func = onCompactClose },
        .content = .{ .view = .init(&host.view, root_view.Main.compact) },
    }) catch return;
    const w = host.compact.?;
    const at = tray.anchor();
    // Under a menu bar at the top; above a taskbar at the bottom.
    const y = if (at.y > 400) at.y - 530 else at.y + at.height + 4;
    if (at.width > 0) w.setPosition(@max(8, at.x + at.width / 2 - width / 2), y);
    host.view.compact_fresh = true;
    w.show();
    w.focus();
    w.redraw();
    host.app.composer.focus();
}

fn fullScreen() bool {
    return if (host.window) |w| w.isFullScreen() else false;
}

fn quit(_: *App) void {
    host.ui_app.quit();
}

pub fn main(init: std.process.Init) !void {
    // Run again by voice input to hold the speech model: no windows.
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1 and std.mem.eql(u8, args[1], speech_worker.flag)) return speech_worker.main(init.gpa, init.io, args[2..]);
    const dir = try paths.dataDir(init.arena.allocator(), init.environ_map);
    const app = try App.create(init.gpa, init.io, init.environ_map, dir);
    theme.registerFonts();
    const use_tray = app.cfg.value.tray;
    const ui_app = try nanoui.App.create(init, .{
        .name = "Clover",
        .quit_on_last_window_closed = !use_tray,
        .on_reopen = onReopen,
    });
    host = .{ .ui_app = ui_app, .app = app, .view = .{ .app = app, .open_main = openMain, .quit = quit, .full_screen = fullScreen } };
    app.queue.wake = wake;
    app.redraw = redraw;
    app.live = true;
    app.refreshModels();
    defer {
        // The turn in flight ends before the windows it draws into go.
        app.stop();
        host.view.deinit();
        ui_app.destroy();
        app.destroy();
    }
    host.window = try mainWindow();
    if (use_tray) {
        host.tray = ui_app.newTray(.{
            .symbol = "sparkle",
            .tooltip = "Clover",
            .on_click = .{ .ctx = &host, .func = onTray },
        }) catch |e| blk: {
            // Headless runs have no tray; a desktop without one still works.
            if (e != error.Hidden) std.log.warn("no system tray: {s}", .{@errorName(e)});
            break :blk null;
        };
    }
    try ui_app.run();
}
