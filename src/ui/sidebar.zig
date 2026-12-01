//! The sidebar, after T3 Code's: name, new chat and search, the chats by
//! day, and the screens along the bottom. On a settings screen it is that
//! screen's navigation instead.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const anim = @import("anim.zig");
const app_mod = @import("../app.zig");
const util = @import("../core/util.zig");
const App = app_mod.App;
const View = app_mod.View;

pub const width = 260;
const row_height = 32;
/// The space the rows keep from the sidebar's edges. The chat list's own
/// padding, so that its scrollbar runs down the edge, not over the rows.
const inset = 8;

pub fn view(c: *ui.Context, app: *App, inset_top: f32) void {
    const x = theme.extraOf(c);
    const bar = ui.div(c).column().w(width).hFull().bg(x.sidebar);
    defer bar.end();
    {
        const head = ui.div(c).row().wFull().h(52).itemsCenter().gap(6).pl(@max(inset, inset_top)).pr(inset);
        defer head.end();
        c.node(head.index).style.window_drag = true;
        if (widgets.iconButton(c, "sidebar.left", "Hide sidebar", false)) app.sidebar_open = false;
        ui.text(c, "CLOVER", .{ .size = 15, .family = theme.pixel, .tracking = 0.5 });
        // New chat sits at the head's end, not in a row of its own.
        if (app.view == .chat) {
            ui.spacer(c);
            if (widgets.iconButton(c, "square.and.pencil", comptime "New chat (" ++ shortcut("N") ++ ")", false)) app.newChat();
        }
    }
    // As T3 Code: on a settings screen the sidebar is its navigation.
    if (app.view != .chat) return navigation(c, app);
    {
        const top = ui.div(c).column().wFull().px(inset).pb(8);
        defer top.end();
        widgets.search(c, &app.search, "Search chats");
    }
    chats(c, app);
    footer(c, app);
}

fn shortcut(comptime key: []const u8) []const u8 {
    return if (builtin.os.tag == .macos) "⌘" ++ key else "Ctrl+" ++ key;
}

/// The screens, as icons spread evenly along the foot of the sidebar.
fn footer(c: *ui.Context, app: *App) void {
    ui.div(c).wFull().h(1).bg(c.theme.border).end();
    const foot = ui.div(c).row().wFull().h(48).itemsCenter().justifyBetween().px(inset + 4);
    defer foot.end();
    const items = [_]struct { icon: []const u8, hint: []const u8, view: View }{
        .{ .icon = "network", .hint = "Providers", .view = .providers },
        .{ .icon = "chart.bar.xaxis", .hint = "Usage", .view = .usage },
        .{ .icon = "wrench.and.screwdriver", .hint = "MCP servers", .view = .mcp },
        .{ .icon = "sparkles", .hint = "Skills", .view = .skills },
        .{ .icon = "person.fill", .hint = "Agents", .view = .agents },
        .{ .icon = "gearshape", .hint = "Settings", .view = .settings },
    };
    for (items, 0..) |item, i| {
        ui.keyInt(c, i);
        if (widgets.iconButtonSized(c, item.icon, item.hint, app.view == item.view, 32))
            app.view = if (app.view == item.view) .chat else item.view;
    }
}

const Screen = struct { icon: []const u8, label: []const u8, view: View };
const Group = struct { title: []const u8, screens: []const Screen };

/// The settings navigation, in T3 Code's groups.
const groups = [_]Group{
    .{ .title = "", .screens = &.{
        .{ .icon = "gearshape", .label = "General", .view = .settings },
        .{ .icon = "waveform.path.ecg", .label = "Voice input", .view = .voice },
    } },
    .{ .title = "Models", .screens = &.{
        .{ .icon = "network", .label = "Providers", .view = .providers },
        .{ .icon = "chart.bar.xaxis", .label = "Usage", .view = .usage },
    } },
    .{ .title = "Extensions", .screens = &.{
        .{ .icon = "wrench.and.screwdriver", .label = "MCP servers", .view = .mcp },
        .{ .icon = "sparkles", .label = "Skills", .view = .skills },
        .{ .icon = "person.fill", .label = "Agents", .view = .agents },
    } },
};

/// A row of the sidebar: icon, label, and an optional hint at its end.
fn navRow(c: *ui.Context, icon: []const u8, label: []const u8, active: bool, hint: []const u8) bool {
    const th = c.theme;
    const x = theme.extraOf(c);
    ui.key(c, label);
    const row = ui.div(c).row().wFull().h(32).px(10).gap(10).itemsCenter().rounded(8).hover(x.row_hover).control();
    defer row.end();
    anim.press(c, row);
    const on = c.animate(row.id(), 0x4e4156, if (active) 1 else 0, 18);
    if (on > 0.01) _ = row.bg(x.row_active.alpha(on * x.row_active.a));
    const bright = active or row.hovered();
    ui.icon(c, icon, .{ .size = 14, .color = if (bright) th.text else th.muted });
    {
        const name = ui.div(c).column().grow().minW(0);
        defer name.end();
        ui.text(c, label, .{ .size = 13, .color = if (bright) th.text else th.text.alpha(0.82), .truncate = .ellipsis });
    }
    if (hint.len > 0) ui.text(c, hint, .{ .size = 11, .family = theme.mono, .color = x.faint });
    c.addA11y(row.index, .button, label, "", active, true);
    return row.clicked();
}

fn navigation(c: *ui.Context, app: *App) void {
    const col = ui.div(c).column().wFull().grow().px(inset).gap(2);
    defer col.end();
    for (groups) |g| {
        ui.key(c, g.title);
        if (g.title.len > 0) {
            const label = ui.div(c).wFull().px(10).pt(14).pb(4);
            defer label.end();
            ui.text(c, g.title, .{ .size = 11.5, .weight = .medium, .color = theme.extraOf(c).faint });
        }
        for (g.screens) |s| if (navRow(c, s.icon, s.label, app.view == s.view, "")) {
            app.view = s.view;
        };
    }
    ui.spacer(c);
    const foot = ui.div(c).column().wFull().gap(2).pb(10);
    defer foot.end();
    if (navRow(c, "info.circle", "About Clover", app.view == .about, "")) app.view = .about;
    if (navRow(c, "arrow.left", "Back to chats", false, "Esc")) app.view = .chat;
}

/// A day heading or a chat, as one fixed-height row of the list.
const Item = union(enum) { heading: []const u8, chat: u32 };

fn dayLabel(days: i64) []const u8 {
    if (days <= 0) return "Today";
    if (days == 1) return "Yesterday";
    if (days < 7) return "Previous 7 days";
    if (days < 30) return "Previous 30 days";
    return "Older";
}

fn chats(c: *ui.Context, app: *App) void {
    const x = theme.extraOf(c);
    const th = c.theme;
    const query = app.search.text();
    const now = util.nowSec(app.io);
    // Built in the frame, for the chats that match; the list draws only
    // the rows in view.
    var items: std.ArrayList(Item) = .empty;
    var last: []const u8 = "";
    var found: usize = 0;
    for (app.chats, 0..) |m, i| {
        if (!widgets.contains(m.title, query)) continue;
        found += 1;
        const label = dayLabel(util.daysBetween(m.updated, now));
        if (!std.mem.eql(u8, label, last)) {
            items.append(c.alloc(), .{ .heading = label }) catch break;
            last = label;
        }
        items.append(c.alloc(), .{ .chat = @intCast(i) }) catch break;
    }
    if (found == 0) {
        const empty = ui.div(c).column().wFull().grow().itemsCenter().pt(32).gap(6).px(16);
        defer empty.end();
        ui.icon(c, if (query.len > 0) "magnifyingglass" else "doc.text", .{ .size = 16, .color = x.faint });
        ui.text(c, if (query.len > 0) "No matching chats" else "No chats yet", .{ .size = 12, .color = th.muted });
        return;
    }
    var open: ?usize = null;
    var remove: ?usize = null;
    {
        var rows = ui.list(c, .{ .count = items.items.len, .row_height = row_height, .gap = 1, .padding = .{ .left = inset, .right = inset, .bottom = 8 } });
        defer rows.end();
        while (rows.next()) |i| switch (items.items[i]) {
            .heading => |label| {
                const h = ui.div(c).row().wFull().h(row_height).px(10).pb(4).itemsEnd();
                defer h.end();
                ui.text(c, label, .{ .size = 11, .weight = .medium, .color = x.faint });
            },
            .chat => |index| {
                const m = app.chats[index];
                const selected = app.view == .chat and app.conv != null and std.mem.eql(u8, app.conv.?.id, m.id);
                const row = ui.div(c).row().wFull().h(row_height).pl(10).pr(4).gap(6).itemsCenter().rounded(8).hover(x.row_hover).control();
                defer row.end();
                const on = c.animate(row.id(), 0x53454c, if (selected) 1 else 0, 18);
                if (on > 0.01) _ = row.bg(x.row_active.alpha(on * x.row_active.a));
                {
                    const title = ui.div(c).column().grow().minW(0);
                    defer title.end();
                    ui.text(c, m.title, .{ .size = 13, .truncate = .ellipsis, .color = if (selected) th.text else th.text.alpha(0.86) });
                }
                // The end of the row holds one thing at a time in the same
                // room: a spinner while answering, the delete button under
                // the pointer, otherwise the age. Nothing moves.
                const live = app.engine.busy() and std.mem.eql(u8, m.id, app.liveId());
                const slot = ui.div(c).w(34).h(22).row().itemsCenter().justifyEnd();
                defer slot.end();
                const hovered = row.hovered();
                if (live) {
                    const s = ui.div(c).size(22, 22).center();
                    defer s.end();
                    anim.spinner(c, 12, th.accent);
                } else {
                    // The age stays where it is, fading under the button.
                    const age = ui.div(c);
                    defer age.end();
                    _ = anim.reveal(c, age, !hovered);
                    ui.text(c, widgets.ago(c, m.updated, now), .{ .size = 11, .family = theme.mono, .color = x.faint });
                }
                if (hovered) {
                    const del = ui.div(c).absolute().offset(12, 0).size(22, 22).center().rounded(6).hover(x.row_active).control();
                    defer del.end();
                    anim.enter(c, del, 0);
                    ui.icon(c, "trash", .{ .size = 12, .color = if (del.hovered()) th.danger else th.muted });
                    c.addA11y(del.index, .button, "Delete chat", "", false, true);
                    ui.tooltip(c, del.index, "Delete chat", .{});
                    if (del.clicked()) remove = index;
                }
                if (row.clicked() and remove == null) open = index;
            },
        };
    }
    if (remove) |i| app.deleteChat(app.chats[i].id) else if (open) |i| app.openChat(app.chats[i].id);
}
