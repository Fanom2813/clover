//! The two views: the main window and the tray's compact chat.
const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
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
    usage: usage.State = .{},
    palette: palette.Palette = .{},
    /// What the main window showed last, to bring a new screen in.
    shown: View = .chat,
    /// The sidebar over a narrow window, and what it was opened on (it
    /// closes once something else is chosen).
    drawer: bool = false,
    drawer_on: [32]u8 = undefined,
    drawer_on_len: usize = 0,
    drawer_view: View = .chat,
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

        const narrow = c.size.w < widgets.narrow;
        const mod_cmd = builtin.os.tag == .macos;
        if (c.shortcut(.{ .key = 'n', .cmd = mod_cmd, .ctrl = !mod_cmd })) app.newChat();
        if (c.shortcut(.{ .key = 'b', .cmd = mod_cmd, .ctrl = !mod_cmd })) {
            if (narrow) m.toggleDrawer() else app.sidebar_open = !app.sidebar_open;
        }
        if (c.shortcut(.{ .key = 'k', .cmd = mod_cmd, .ctrl = !mod_cmd })) m.palette.show();
        if (c.shortcut(.{ .key = ui.Shortcut.escape }) and !m.palette.open) {
            if (m.drawer) m.drawer = false else if (app.view != .chat) app.view = .chat;
        }
        // The drawer has done its work once a chat or a screen is chosen.
        if (m.drawer and (app.view != m.drawer_view or !std.mem.eql(u8, m.drawer_on[0..m.drawer_on_len], m.currentChat()))) m.drawer = false;
        if (!narrow) m.drawer = false;

        const root = ui.div(c).row().sizeFull().bg(c.theme.background).itemsStretch();
        defer root.end();
        const side = anim.slide(c, "sidebar", app.sidebar_open and !narrow);
        if (side > 0.001) {
            ui.key(c, "side");
            const d = ui.div(c).row().w((sidebar.width + 1) * side).hFull().clip();
            defer d.end();
            sidebar.view(c, app, m.lightsRoom());
            ui.div(c).w(1).hFull().bg(c.theme.border).end();
        }
        // Providers on a wide window is three panes, like Mail: its list
        // runs the full height beside the sidebar, the bar over the rest.
        const panes = app.view == .providers and !narrow;
        if (panes) {
            ui.key(c, "list-pane");
            const pane = ui.div(c).column().w(providers.pane_width).hFull();
            defer pane.end();
            {
                const bar = ui.div(c).row().wFull().h(52).px(12).gap(6).itemsCenter();
                defer bar.end();
                c.node(bar.index).style.window_drag = true;
                _ = lead(m, c, narrow, 12);
                providers.searchBox(c, app, &m.forms);
            }
            providers.browse(c, app, &m.forms);
        }
        if (panes) ui.div(c).w(1).hFull().bg(c.theme.border).end();
        {
            const main = ui.div(c).column().grow().minW(0).hFull();
            defer main.end();
            header(m, c, narrow, !panes);
            ui.key(c, "screen");
            const screen = ui.div(c).column().wFull().grow().minW(0);
            defer screen.end();
            if (m.shown != app.view) anim.replay(c, screen.id());
            m.shown = app.view;
            anim.enter(c, screen, 6);
            m.page(c);
        }
        m.drawerView(c, narrow);
        // Forms over the page, outside its scrolling.
        if (app.view != .chat) {
            extensions.dialogs(c, app, &m.forms);
            providers.dialogs(c, app, &m.forms);
        }
        palette.view(c, app, &m.palette);
        // Countdowns ask for their own frames (Usage, a resting provider).
    }

    /// Opens or closes the sidebar over a narrow window.
    fn toggleDrawer(m: *Main) void {
        m.drawer = !m.drawer;
        const id = m.currentChat();
        m.drawer_on_len = @min(id.len, m.drawer_on.len);
        @memcpy(m.drawer_on[0..m.drawer_on_len], id[0..m.drawer_on_len]);
        m.drawer_view = m.app.view;
    }

    fn currentChat(m: *const Main) []const u8 {
        return if (m.app.conv) |conv| conv.id else "";
    }

    /// The sidebar sliding over a narrow window, above a dimmed page.
    fn drawerView(m: *Main, c: *ui.Context, narrow: bool) void {
        const t = anim.slide(c, "drawer", m.drawer and narrow);
        if (t <= 0.001) return;
        ui.key(c, "drawer-scrim");
        const scrim = ui.div(c).fixed().sizeFull().layer(15).bg(.{ .a = 0.45 * t }).occlude();
        if (scrim.clicked()) m.drawer = false;
        scrim.end();
        ui.key(c, "drawer");
        const w: f32 = @min(sidebar.width, c.size.w - 48);
        const panel = ui.div(c).fixed().offset(-(w + 12) * (1 - t), 0).w(w).hFull().layer(16).clip().occlude().shadow(.{ .color = .{ .a = 0.35 * t }, .blur = 30, .x = 6 });
        defer panel.end();
        // The drawer's own toggle closes it, not the wide sidebar.
        const was = m.app.sidebar_open;
        sidebar.view(c, m.app, m.lightsRoom());
        if (m.app.sidebar_open != was) {
            m.app.sidebar_open = was;
            m.drawer = false;
        }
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
                    .providers => if (c.size.w < widgets.narrow) providers.view(c, app, &m.forms) else providers.current(c, app, &m.forms),
                    .usage => usage.view(c, app, &m.usage),
                    .mcp => extensions.mcp(c, app, &m.forms),
                    .skills => extensions.skills(c, app, &m.forms),
                    .agents => extensions.agents(c, app, &m.forms),
                    .settings => settings.view(c, app),
                    .voice => settings.voicePage(c, app),
                    .about => settings.about(c, app),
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
    // Always one of ours, never null: nanoui sets the frame's fonts from the
    // theme it passes in, before the view runs, and its own system themes
    // name no font, so "System" used to draw in SF Pro, not Geist, and every
    // text width (and so the spacing) changed with the appearance.
    const use: ui.Theme = switch (app.cfg.value.appearance) {
        .system => if (nanoui.isDark()) theme.dark else theme.light,
        .light => theme.light,
        .dark => theme.dark,
    };
    c.theme_chosen = use;
    // Once nanoui passes ours (from the next pass on), keep what it passes:
    // that carries the system's Increase Contrast.
    if (c.theme.dark != use.dark or c.theme.font == null) c.theme = use;
}

/// What the leftmost bar starts with when the sidebar is away: room for
/// the window's buttons, and a way to bring the sidebar back.
fn lead(m: *Main, c: *ui.Context, narrow: bool, padded: f32) bool {
    const app = m.app;
    if (!narrow and app.sidebar_open) return false;
    ui.div(c).w(@max(0, m.lightsRoom() - 4 - padded)).h(1).end();
    if (widgets.iconButton(c, "sidebar.left", "Show sidebar", m.drawer)) {
        if (narrow) m.toggleDrawer() else app.sidebar_open = true;
    }
    if (app.view == .chat and widgets.iconButton(c, "square.and.pencil", "New chat", false)) app.newChat();
    return true;
}

/// The bar over the page. `leftmost`: nothing stands between it and the
/// sidebar (the Providers list pane does), so it starts with `lead`.
fn header(m: *Main, c: *ui.Context, narrow: bool, leftmost: bool) void {
    const app = m.app;
    const th = c.theme;
    const bar = ui.div(c).row().wFull().h(52).pr(12).gap(6).itemsCenter();
    defer bar.end();
    c.node(bar.index).style.window_drag = true;
    if (!leftmost or !lead(m, c, narrow, 0)) ui.div(c).w(10).h(1).end();
    const title: []const u8 = switch (app.view) {
        .chat => if (app.conv) |conv| conv.title else "New chat",
        .providers => "Providers",
        .usage => "Usage",
        .mcp => "MCP servers",
        .skills => "Skills",
        .agents => "Agents",
        .settings => "General",
        .voice => "Voice input",
        .about => "About",
    };
    const name = ui.div(c).row().grow().minW(0).gap(6).itemsCenter().pl(6);
    // On a settings screen, where it is: "Settings / Providers".
    if (app.view != .chat) {
        ui.text(c, "Settings", .{ .size = 13, .color = th.muted });
        ui.text(c, "/", .{ .size = 13, .color = theme.extraOf(c).faint });
    }
    if (app.view == .chat) {
        if (app.agent()) |g| {
            ui.text(c, g.name, .{ .size = 13, .color = th.muted });
            ui.text(c, "/", .{ .size = 13, .color = theme.extraOf(c).faint });
        }
    }
    {
        const t = ui.div(c).column().grow().minW(0);
        defer t.end();
        ui.text(c, title, .{ .size = 13.5, .weight = .medium, .truncate = .ellipsis });
    }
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
