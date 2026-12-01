//! Settings.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const config = @import("../core/config.zig");
const App = @import("../app.zig").App;

pub const version = "0.1.0";

pub fn view(c: *ui.Context, app: *App) void {
    const th = c.theme;
    const page = widgets.Page.begin(c, "settings");
    defer page.end();
    widgets.heading(c, "Settings", "Everything stays on this computer, except what you send to the providers you connect.");
    var v = app.cfg.value;
    var changed = false;

    widgets.section(c, "APPEARANCE");
    var look: usize = @intFromEnum(v.appearance);
    if (ui.segmented(c, &.{ "System", "Light", "Dark" }, &look)) {
        v.appearance = @enumFromInt(look);
        changed = true;
    }

    widgets.section(c, "ROTATION");
    var strategy: usize = @intFromEnum(v.strategy);
    if (ui.segmented(c, &.{ "In order", "Round robin" }, &strategy)) {
        v.strategy = @enumFromInt(strategy);
        changed = true;
    }
    ui.text(c, if (v.strategy == .priority) "The first healthy provider in your order answers; the next takes over when it fails or runs out." else "Each request starts with the next provider, spreading use across free tiers.", .{ .size = 12, .color = th.muted, .wrap = true });

    widgets.section(c, "SYSTEM TRAY");
    if (widgets.toggleRow(c, "Show Clover in the menu bar or system tray", "Click it for a compact chat. Closing the window keeps Clover there. Takes effect at the next start.", &v.tray)) changed = true;

    widgets.section(c, "DATA");
    ui.text(c, app.root.path, .{ .size = 12, .family = theme.mono, .color = th.muted, .wrap = true });
    {
        const row = ui.div(c).row().gap(8);
        defer row.end();
        if (widgets.iconTextButton(c, "folder", "Open data folder", .secondary)) _ = nanoui.shell.openPath(app.root.path);
    }
    ui.text(c, "Chats are plain JSON lines there. API keys and tokens are not: they are only in the system credential store.", .{ .size = 12, .color = th.muted, .wrap = true });

    widgets.section(c, "ABOUT");
    ui.text(c, "CLOVER " ++ version, .{ .size = 14, .family = theme.pixel });
    ui.text(c, "Native Zig, drawn with nanoui. Geist fonts by Vercel (OFL). Interface after T3 Code (MIT).", .{ .size = 12, .color = th.muted, .wrap = true });

    if (changed) app.cfg.commit(v) catch |e| app.failed("Could not save", e);
}
