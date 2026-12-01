//! The two views: the main window and the tray's compact chat.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const anim = @import("anim.zig");
const sidebar = @import("sidebar.zig");
const chat = @import("chat.zig");
const providers = @import("providers.zig");
const usage = @import("usage.zig");
const extensions = @import("extensions.zig");
const settings = @import("settings.zig");
const palette = @import("palette.zig");
const Forms = @import("forms.zig").Forms;
const App = @import("../app.zig").App;
const View = @import("../app.zig").View;

/// Room the macOS traffic lights take at the top left.
const lights = if (builtin.os.tag == .macos) 68 else 4;

pub const Main = struct {
    app: *App,
    forms: Forms = .{},
    palette: palette.Palette = .{},
    /// What the main window showed last, to bring a new screen in.
    shown: View = .chat,
    /// Set by the host as the tray's chat opens.
    compact_fresh: bool = false,
    /// Set by the host: opens the window again from the compact chat.
    open_main: ?*const fn (*App) void = null,
    /// Set by the host: whether the main window fills the screen, where
    /// macOS hides the traffic lights.
    full_screen: ?*const fn () bool = null,
    /// Set by the host: ends Clover (the tray has no menu of its own).
    quit: ?*const fn (*App) void = null,

    pub fn deinit(m: *Main) void {
        @import("markdown.zig").resetParsed();
        m.forms.deinit(m.app.gpa);
        m.palette.query.deinit();
    }

    pub fn view(m: *Main, c: *ui.Context) void {
        const app = m.app;
        app.cfg.collect();
        applyTheme(c, app);
        // Events that arrived without a wake (tests, or a window just shown).
        if (app.drain()) c.changed = true;

        if (c.shortcut(.{ .key = 'n', .cmd = builtin.os.tag == .macos, .ctrl = builtin.os.tag != .macos })) app.newChat();
        if (c.shortcut(.{ .key = 'b', .cmd = builtin.os.tag == .macos, .ctrl = builtin.os.tag != .macos })) app.sidebar_open = !app.sidebar_open;
        if (c.shortcut(.{ .key = 'k', .cmd = builtin.os.tag == .macos, .ctrl = builtin.os.tag != .macos })) m.palette.show();
        if (c.shortcut(.{ .key = ui.Shortcut.escape }) and app.view != .chat and !m.palette.open) app.view = .chat;

        const root = ui.div(c).row().sizeFull().bg(c.theme.background).itemsStretch();
        defer root.end();
        const side = anim.slide(c, "sidebar", app.sidebar_open);
        if (side > 0.001) {
            ui.key(c, "side");
            const d = ui.div(c).row().w((sidebar.width + 1) * side).hFull().clip();
            defer d.end();
            sidebar.view(c, app, m.lightsRoom());
            ui.div(c).w(1).hFull().bg(c.theme.border).end();
        }
        const main = ui.div(c).column().grow().minW(0).hFull();
        defer main.end();
        header(c, app, m.lightsRoom());
        {
            ui.key(c, "screen");
            const screen = ui.div(c).column().wFull().grow();
            defer screen.end();
            if (m.shown != app.view) anim.replay(c, screen.id());
            m.shown = app.view;
            anim.enter(c, screen, 6);
            m.page(c);
        }
        palette.view(c, app, &m.palette);
        // Countdowns on screen tick.
        if (app.view == .usage or app.view == .providers) c.frameIn(1);
    }

    /// As T3 Code: the room for the traffic lights goes when they do.
    fn lightsRoom(m: *const Main) f32 {
        const full = if (m.full_screen) |f| f() else false;
        return if (full) 4 else lights;
    }

    fn page(m: *Main, c: *ui.Context) void {
        const app = m.app;
        switch (app.view) {
            .chat => chat.view(c, app),
            else => {
                // The pages show the app's complaints above themselves.
                if (app.banner.items.len > 0) banner(c, app);
                const body = ui.div(c).column().wFull().grow();
                defer body.end();
                switch (app.view) {
                    .providers => providers.view(c, app, &m.forms),
                    .usage => usage.view(c, app),
                    .mcp => extensions.mcp(c, app, &m.forms),
                    .skills => extensions.skills(c, app, &m.forms),
                    .agents => extensions.agents(c, app, &m.forms),
                    .settings => settings.view(c, app),
                    .chat => unreachable,
                }
            },
        }
    }

    pub fn compact(m: *Main, c: *ui.Context) void {
        const app = m.app;
        app.cfg.collect();
        applyTheme(c, app);
        if (app.drain()) c.changed = true;
        ui.key(c, "compact");
        const root = ui.div(c).column().sizeFull().bg(c.theme.background);
        defer root.end();
        if (m.compact_fresh) anim.replay(c, root.id());
        m.compact_fresh = false;
        anim.enter(c, root, -8);
        {
            const head = ui.div(c).row().wFull().h(42).px(12).gap(8).itemsCenter();
            defer head.end();
            ui.text(c, "CLOVER", .{ .size = 13, .family = theme.pixel });
            ui.spacer(c);
            if (widgets.iconButton(c, "square.and.pencil", "New chat", false)) app.newChat();
            if (m.open_main) |open| if (widgets.iconButton(c, "arrow.up.left.and.arrow.down.right", "Open Clover", false)) open(app);
            if (m.quit) |end| if (widgets.iconButton(c, "xmark", "Quit Clover", false)) end(app);
        }
        ui.divider(c);
        if (app.conv != null) {
            chat.timeline(c, app, true);
        } else {
            const empty = ui.div(c).column().wFull().grow().center().gap(6);
            defer empty.end();
            ui.text(c, "Ask anything", .{ .size = 20, .family = theme.serif });
        }
        chat.bottom(c, app, true);
    }
};

fn applyTheme(c: *ui.Context, app: *App) void {
    const chosen: ?ui.Theme = switch (app.cfg.value.appearance) {
        .system => null,
        .light => theme.light,
        .dark => theme.dark,
    };
    // With the system's choice, nanoui's light or dark says which of ours.
    const use = chosen orelse if (c.theme.dark) theme.dark else theme.light;
    c.theme_chosen = chosen;
    c.theme = use;
}

fn header(c: *ui.Context, app: *App, room: f32) void {
    const th = c.theme;
    const bar = ui.div(c).row().wFull().h(52).px(16).gap(8).itemsCenter();
    defer bar.end();
    c.node(bar.index).style.window_drag = true;
    if (!app.sidebar_open) {
        const gap = ui.div(c).w(@max(0, room - 16)).h(1);
        gap.end();
        if (widgets.iconButton(c, "sidebar.left", "Show sidebar", false)) app.sidebar_open = true;
    }
    const title: []const u8 = switch (app.view) {
        .chat => if (app.conv) |conv| conv.title else "New chat",
        .providers => "Providers",
        .usage => "Usage",
        .mcp => "MCP servers",
        .skills => "Skills",
        .agents => "Agents",
        .settings => "Settings",
    };
    if (app.view == .chat) {
        if (app.agent()) |g| {
            ui.text(c, g.name, .{ .size = 13, .color = th.muted });
            ui.text(c, "/", .{ .size = 13, .color = th.muted });
        }
    }
    const name = ui.div(c).column().grow().minW(0);
    ui.text(c, title, .{ .size = 13.5, .weight = .medium, .truncate = .ellipsis });
    name.end();
    if (app.view != .chat and widgets.iconButton(c, "xmark", "Back to the chat", false)) app.view = .chat;
}

fn banner(c: *ui.Context, app: *App) void {
    const th = c.theme;
    ui.key(c, "page-banner");
    const box = ui.div(c).row().wFull().px(16).py(8).gap(8).itemsCenter().bg(th.danger.alpha(0.1));
    defer box.end();
    {
        const body = ui.div(c).column().grow().minW(0);
        defer body.end();
        ui.text(c, app.banner.items, .{ .size = 12.5, .wrap = true });
    }
    if (widgets.iconButton(c, "xmark", "Dismiss", false)) app.banner.clearRetainingCapacity();
}
