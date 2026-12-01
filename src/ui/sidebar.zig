//! The sidebar, after T3 Code's: name, search and new chat, the chats, and
//! the screens along the bottom.
const std = @import("std");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const anim = @import("anim.zig");
const app_mod = @import("../app.zig");
const util = @import("../core/util.zig");
const App = app_mod.App;

pub const width = 256;
const row_height = 46;

pub fn view(c: *ui.Context, app: *App, inset_top: f32) void {
    const x = theme.extraOf(c);
    const th = c.theme;
    const bar = ui.div(c).column().w(width).hFull().bg(x.sidebar).px(8).gap(2);
    defer bar.end();
    {
        const head = ui.div(c).row().wFull().h(52).itemsCenter().gap(8).pl(inset_top);
        defer head.end();
        c.node(head.index).style.window_drag = true;
        if (widgets.iconButton(c, "sidebar.left", "Hide sidebar", false)) app.sidebar_open = false;
        ui.text(c, "CLOVER", .{ .size = 15, .family = theme.pixel, .tracking = 0.5 });
    }
    // As T3 Code: on a settings screen the sidebar is its navigation.
    if (app.view != .chat) return navigation(c, app);
    {
        const row = ui.div(c).row().wFull().h(34).px(8).gap(8).itemsCenter();
        defer row.end();
        ui.icon(c, "magnifyingglass", .{ .size = 13, .color = th.muted });
        _ = ui.textField(c, &app.search, .{ .placeholder = "Search", .width = .fill, .size = 13, .bare = true });
        if (widgets.iconButton(c, "square.and.pencil", "New chat", false)) app.newChat();
    }
    chats(c, app);
    {
        const foot = ui.div(c).row().wFull().h(48).itemsCenter().gap(4).px(4);
        defer foot.end();
        const items = [_]struct { icon: []const u8, hint: []const u8, view: app_mod.View }{
            .{ .icon = "gearshape", .hint = "Settings", .view = .settings },
            .{ .icon = "network", .hint = "Providers", .view = .providers },
            .{ .icon = "chart.bar.xaxis", .hint = "Usage", .view = .usage },
            .{ .icon = "wrench.and.screwdriver", .hint = "MCP servers", .view = .mcp },
            .{ .icon = "sparkles", .hint = "Skills", .view = .skills },
            .{ .icon = "person.fill", .hint = "Agents", .view = .agents },
        };
        for (items, 0..) |item, i| {
            ui.keyInt(c, i);
            if (widgets.iconButton(c, item.icon, item.hint, app.view == item.view))
                app.view = if (app.view == item.view) .chat else item.view;
        }
    }
}

const screens = [_]struct { icon: []const u8, label: []const u8, view: app_mod.View }{
    .{ .icon = "gearshape", .label = "General", .view = .settings },
    .{ .icon = "network", .label = "Providers", .view = .providers },
    .{ .icon = "chart.bar.xaxis", .label = "Usage", .view = .usage },
    .{ .icon = "wrench.and.screwdriver", .label = "MCP servers", .view = .mcp },
    .{ .icon = "sparkles", .label = "Skills", .view = .skills },
    .{ .icon = "person.fill", .label = "Agents", .view = .agents },
};

fn navRow(c: *ui.Context, icon: []const u8, label: []const u8, active: bool) bool {
    const x = theme.extraOf(c);
    ui.key(c, label);
    const row = ui.div(c).row().wFull().h(32).px(10).gap(10).itemsCenter().rounded(8).hover(x.row_hover).control();
    defer row.end();
    const on = c.animate(row.id(), 0x4e4156, if (active) 1 else 0, 18);
    if (on > 0.01) _ = row.bg(x.row_active.alpha(on * x.row_active.a));
    ui.icon(c, icon, .{ .size = 13, .color = if (active) c.theme.text else c.theme.muted });
    ui.text(c, label, .{ .size = 13, .color = if (active) c.theme.text else c.theme.muted });
    c.addA11y(row.index, .button, label, "", active, true);
    return row.clicked();
}

fn navigation(c: *ui.Context, app: *App) void {
    for (screens) |s| if (navRow(c, s.icon, s.label, app.view == s.view)) {
        app.view = s.view;
    };
    ui.spacer(c);
    {
        const back = ui.div(c).column().wFull().pb(10);
        defer back.end();
        if (navRow(c, "arrow.left", "Back", false)) app.view = .chat;
    }
}

fn chats(c: *ui.Context, app: *App) void {
    const x = theme.extraOf(c);
    const th = c.theme;
    const query = app.search.text();
    var matches: std.ArrayList(u32) = .empty;
    for (app.chats, 0..) |m, i| if (widgets.contains(m.title, query)) matches.append(c.alloc(), @intCast(i)) catch break;
    if (matches.items.len == 0) {
        const empty = ui.div(c).column().wFull().grow().itemsCenter().pt(24);
        defer empty.end();
        ui.text(c, if (query.len > 0) "No matching chats" else "No chats yet", .{ .size = 12, .color = th.muted });
        return;
    }
    const now = util.nowSec(app.io);
    // Only the rows in view are built, however long the history.
    var open: ?usize = null;
    var remove: ?usize = null;
    {
        var rows = ui.list(c, .{ .count = matches.items.len, .row_height = row_height, .gap = 2 });
        defer rows.end();
        while (rows.next()) |i| {
            const m = app.chats[matches.items[i]];
            const selected = app.view == .chat and app.conv != null and std.mem.eql(u8, app.conv.?.id, m.id);
            const row = ui.div(c).column().wFull().h(row_height).px(10).py(5).gap(2).rounded(8).hover(x.row_hover).control();
            defer row.end();
            if (selected) _ = row.bg(x.row_active);
            {
                const top = ui.div(c).row().wFull().h(18).gap(6).itemsCenter();
                defer top.end();
                const title = ui.div(c).column().grow().minW(0);
                ui.text(c, m.title, .{ .size = 13, .truncate = .ellipsis, .color = if (selected) th.text else th.text.alpha(0.88) });
                title.end();
                // The delete button's room is always there, so hovering
                // moves and re-cuts nothing.
                const slot = ui.div(c).size(18, 18);
                defer slot.end();
                if (row.hovered()) {
                    const del = ui.div(c).size(18, 18).center().rounded(4).hover(x.row_active).control();
                    defer del.end();
                    anim.enter(c, del, 0);
                    ui.icon(c, "trash", .{ .size = 11, .color = th.muted });
                    c.addA11y(del.index, .button, "Delete chat", "", false, true);
                    if (del.clicked()) remove = matches.items[i];
                }
            }
            const live = app.engine.busy() and std.mem.eql(u8, m.id, app.liveId());
            ui.text(c, if (live) "Answering…" else widgets.ago(c, m.updated, now), .{ .size = 11, .family = theme.mono, .color = if (live) th.accent else x.faint });
            if (row.clicked() and remove == null) open = matches.items[i];
        }
    }
    if (remove) |i| app.deleteChat(app.chats[i].id) else if (open) |i| app.openChat(app.chats[i].id);
}
