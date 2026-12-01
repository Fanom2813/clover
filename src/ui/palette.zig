//! The command palette, T3 Code's ⌘K: chats and screens by typing.
const std = @import("std");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const anim = @import("anim.zig");
const app_mod = @import("../app.zig");
const App = app_mod.App;

const max_results = 10;
const layer = 20;

pub const Palette = struct {
    open: bool = false,
    query: ui.TextBuffer = .{},
    selected: usize = 0,
    /// Just opened: its entrance plays again.
    fresh: bool = false,

    pub fn show(p: *Palette) void {
        p.open = !p.open;
        p.fresh = p.open;
        p.query.clear();
        p.query.focus();
        p.selected = 0;
    }
};

const Action = union(enum) { new_chat, view: app_mod.View, chat: usize };
const Item = struct { label: []const u8, hint: []const u8, icon: []const u8, action: Action };

const commands = [_]Item{
    .{ .label = "New chat", .hint = "Command", .icon = "square.and.pencil", .action = .new_chat },
    .{ .label = "Providers", .hint = "Screen", .icon = "network", .action = .{ .view = .providers } },
    .{ .label = "Usage", .hint = "Screen", .icon = "chart.bar.xaxis", .action = .{ .view = .usage } },
    .{ .label = "MCP servers", .hint = "Screen", .icon = "wrench.and.screwdriver", .action = .{ .view = .mcp } },
    .{ .label = "Skills", .hint = "Screen", .icon = "sparkles", .action = .{ .view = .skills } },
    .{ .label = "Agents", .hint = "Screen", .icon = "person.fill", .action = .{ .view = .agents } },
    .{ .label = "Settings", .hint = "Screen", .icon = "gearshape", .action = .{ .view = .settings } },
    .{ .label = "Voice input", .hint = "Screen", .icon = "waveform.path.ecg", .action = .{ .view = .voice } },
    .{ .label = "About Clover", .hint = "Screen", .icon = "info.circle", .action = .{ .view = .about } },
};

fn results(c: *ui.Context, app: *App, query: []const u8) []const Item {
    var out: std.ArrayList(Item) = .empty;
    const a = c.alloc();
    for (commands) |item| if (widgets.contains(item.label, query)) out.append(a, item) catch break;
    for (app.chats, 0..) |m, i| {
        if (out.items.len >= max_results) break;
        if (widgets.contains(m.title, query)) out.append(a, .{ .label = m.title, .hint = "Chat", .icon = "doc.text", .action = .{ .chat = i } }) catch break;
    }
    return out.items[0..@min(out.items.len, max_results)];
}

fn run(app: *App, action: Action) void {
    switch (action) {
        .new_chat => app.newChat(),
        .view => |v| app.view = v,
        .chat => |i| if (i < app.chats.len) app.openChat(app.chats[i].id),
    }
}

/// Drawn last, over everything.
pub fn view(c: *ui.Context, app: *App, p: *Palette) void {
    if (!p.open) return;
    const th = c.theme;
    const x = theme.extraOf(c);
    ui.key(c, "palette-backdrop");
    const back = ui.div(c).column().fixed().sizeFull().layer(layer).itemsCenter().bg(.{ .a = 0.5 }).occlude().pt(90);
    defer back.end();
    ui.key(c, "palette");
    const box = ui.div(c).column().w(560).rounded(14).bg(th.surface).border(th.border).p(6).gap(2).occlude().shadow(.{ .color = .{ .a = 0.5 }, .blur = 40, .y = 16 });
    if (p.fresh) anim.replay(c, box.id());
    p.fresh = false;
    anim.pop(c, box);
    const found = blk: {
        defer box.end();
        const head = ui.div(c).row().wFull().px(10).py(8).gap(10).itemsCenter();
        const entry = field: {
            defer head.end();
            ui.icon(c, "magnifyingglass", .{ .size = 14, .color = th.muted });
            break :field ui.textField(c, &p.query, .{ .placeholder = "Search chats and screens", .width = .fill, .size = 14, .bare = true });
        };
        ui.divider(c);
        if (entry.changed) p.selected = 0;
        const items = results(c, app, p.query.text());
        if (items.len == 0) ui.text(c, "Nothing matches", .{ .size = 13, .color = th.muted });
        if (c.shortcut(.{ .key = ui.Shortcut.down }) and items.len > 0) p.selected = (p.selected + 1) % items.len;
        if (c.shortcut(.{ .key = ui.Shortcut.up }) and items.len > 0) p.selected = (p.selected + items.len - 1) % items.len;
        var chosen: ?Action = null;
        for (items, 0..) |item, i| {
            ui.keyInt(c, i);
            const row = ui.div(c).row().wFull().px(10).py(8).gap(10).itemsCenter().rounded(8).hover(x.row_hover).control();
            defer row.end();
            if (i == p.selected) _ = row.bg(x.row_active);
            ui.icon(c, item.icon, .{ .size = 13, .color = th.muted });
            {
                const label = ui.div(c).column().grow().minW(0);
                defer label.end();
                ui.text(c, item.label, .{ .size = 13, .truncate = .ellipsis });
            }
            ui.text(c, item.hint, .{ .size = 11, .color = x.faint });
            if (row.clicked()) chosen = item.action;
        }
        if (entry.submitted and p.selected < items.len) chosen = items[p.selected].action;
        break :blk chosen;
    };
    const escaped = c.shortcut(.{ .key = ui.Shortcut.escape });
    // A click on the dimmed page around the box closes it.
    const outside = back.clicked();
    if (found) |action| run(app, action);
    if (found != null or escaped or outside) {
        p.open = false;
        c.changed = true;
    }
}
