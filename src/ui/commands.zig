//! The commands the model has running, above the composer: the one the turn
//! waits on, and those left in the background.
const std = @import("std");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const anim = @import("anim.zig");
const util = @import("../core/util.zig");
const App = @import("../app.zig").App;

const Row = struct { open: bool = false };

pub fn view(c: *ui.Context, app: *App) void {
    if (app.shells.count() == 0) return;
    const th = c.theme;
    const x = theme.extraOf(c);
    const waiting = app.engine.waiting_on.load(.acquire);
    const list = app.shells.list(c.alloc(), 4000) catch return;
    ui.key(c, "commands");
    const box = ui.div(c).column().wFull().maxH(280).scrollY().gap(4);
    defer box.end();
    for (list) |s| {
        // One that is over and was waited for is about to be dropped.
        if (!s.background and s.id != waiting) continue;
        ui.keyInt(c, s.id);
        const state = c.state(Row, "command");
        const card = ui.div(c).column().wFull().rounded(10).bg(th.surface).border(th.border);
        defer card.end();
        {
            const head = ui.div(c).row().wFull().px(10).py(5).gap(8).itemsCenter();
            defer head.end();
            {
                const title = ui.div(c).row().grow().minW(0).gap(8).itemsCenter().hover(x.row_hover).control();
                defer title.end();
                anim.chevron(c, state.open, 10, th.muted);
                const line = std.mem.sliceTo(s.command, '\n');
                const name = ui.div(c).column().grow().minW(0);
                defer name.end();
                ui.text(c, util.clip(line, 200), .{ .size = 12, .family = theme.mono, .truncate = .ellipsis });
                if (title.clicked()) {
                    state.open = !state.open;
                    c.changed = true;
                }
            }
            const status = switch (s.state) {
                .running => if (s.background) "in background" else "running",
                .killed => "stopped",
                .exited => c.print("exit {d}", .{s.code}),
            };
            ui.text(c, status, .{ .size = 11, .color = if (s.state == .exited and s.code != 0) th.danger else th.muted });
            if (s.state != .running) {
                if (widgets.iconButton(c, "xmark", "Dismiss", false)) {
                    app.shells.remove(s.id);
                    c.changed = true;
                }
            } else {
                if (s.id == waiting and widgets.button(c, "Move to background", .ghost)) app.engine.to_background.store(true, .release);
                if (widgets.iconButton(c, "stop.circle", "Stop command", false)) _ = app.shells.stop(s.id);
            }
        }
        if (!state.open) continue;
        const body = ui.div(c).column().wFull().px(10).pb(8).maxH(180).scrollY();
        defer body.end();
        c.node(body.index).style.follow_end = true;
        ui.text(c, if (s.output.len == 0) "No output yet." else s.output, .{ .size = 11.5, .family = theme.mono, .mono = true, .color = th.muted, .wrap = true });
    }
}
