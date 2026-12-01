//! Providers: the catalog to search, and for the chosen one its key or
//! sign-in, its place in the rotation, its models and where the facts came
//! from.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const registry = @import("../core/registry.zig");
const catalog = @import("../catalog/catalog.zig");
const util = @import("../core/util.zig");
const quotas = @import("quota.zig");
const cli = @import("../cli/cli.zig");
const App = @import("../app.zig").App;
const Forms = @import("forms.zig").Forms;

const row_height = 44;
const model_row = 40;
const filters = [_][]const u8{ "All", "Mine", "Free", "No key", "Local" };

/// The middle pane's width on a wide window, where Providers is three
/// panes: the settings sidebar, this list, and the chosen one.
pub const pane_width = 300;

/// A narrow window: the list, or the chosen one with a way back to it.
pub fn view(c: *ui.Context, app: *App, f: *Forms) void {
    ui.key(c, "providers");
    if (registry.find(app.cfg.value, f.selection())) |p| return detail(c, app, f, p, true);
    const col = ui.div(c).column().sizeFull();
    defer col.end();
    {
        const head = ui.div(c).column().wFull().px(12).pb(8).gap(8);
        defer head.end();
        searchBox(c, app, f);
        filterChips(c, f);
    }
    list(c, app, f);
}

/// The search, in the middle pane's top bar.
pub fn searchBox(c: *ui.Context, app: *App, f: *Forms) void {
    widgets.search(c, &f.provider_search, c.print("Search {d} providers", .{registry.count(app.cfg.value)}));
}

/// The middle pane below its bar: the filters and the list, down to the
/// window's foot.
pub fn browse(c: *ui.Context, app: *App, f: *Forms) void {
    ui.key(c, "browse");
    {
        const head = ui.div(c).wFull().px(12).pb(8);
        defer head.end();
        filterChips(c, f);
    }
    list(c, app, f);
}

/// The right pane: the chosen provider, or where to start.
pub fn current(c: *ui.Context, app: *App, f: *Forms) void {
    ui.key(c, "providers");
    if (registry.find(app.cfg.value, f.selection())) |p| detail(c, app, f, p, false) else overview(c, app, f);
}

/// The list's filters, as small chips that fit its width.
fn filterChips(c: *ui.Context, f: *Forms) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const row = ui.div(c).row().wFull().gap(4);
    defer row.end();
    for (filters, 0..) |label, i| {
        ui.keyInt(c, i);
        const on = f.filter == i;
        const chip = ui.div(c).row().h(24).px(9).center().rounded(6).hover(x.row_hover).control();
        defer chip.end();
        const t = c.animate(chip.id(), 0x464c54, if (on) 1 else 0, 20);
        if (t > 0.01) _ = chip.bg(x.row_active.alpha(x.row_active.a * t * 1.6));
        ui.text(c, label, .{ .size = 12, .weight = .medium, .color = if (on or chip.hovered()) th.text else th.muted });
        c.addA11y(chip.index, .button, label, "", on, true);
        if (chip.clicked()) f.filter = i;
    }
}

fn matches(app: *App, f: *const Forms, p: registry.Provider) bool {
    const q = f.provider_search.text();
    if (!widgets.contains(p.name, q) and !widgets.contains(p.id, q)) {
        for (p.models) |m| {
            if (q.len > 2 and widgets.contains(m.id, q)) break;
        } else return false;
    }
    return switch (f.filter) {
        1 => app.cfg.setting(p.id) != null,
        2 => p.tier == .permanent or p.tier == .local,
        3 => p.keyless,
        4 => p.tier == .local,
        else => true,
    };
}

fn list(c: *ui.Context, app: *App, f: *Forms) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const cfg = app.cfg.value;
    // Added providers first, in rotation order, then the rest.
    var shown: std.ArrayList(registry.Provider) = .empty;
    for (cfg.providers) |s| if (registry.find(cfg, s.id)) |p| {
        if (matches(app, f, p)) shown.append(c.alloc(), p) catch break;
    };
    for (0..registry.count(cfg)) |i| {
        const p = registry.at(cfg, i);
        if (app.cfg.setting(p.id) == null and matches(app, f, p)) shown.append(c.alloc(), p) catch break;
    }
    // The last row adds one of your own.
    var rows = ui.list(c, .{ .count = shown.items.len + 1, .row_height = row_height, .gap = 1, .padding = .{ .left = 8, .right = 8, .bottom = 8 } });
    defer rows.end();
    while (rows.next()) |i| {
        if (i == shown.items.len) {
            const add = ui.div(c).row().wFull().h(row_height).px(10).gap(10).itemsCenter().rounded(8).hover(x.row_hover).control();
            defer add.end();
            const fg = if (add.hovered()) th.text else th.muted;
            ui.icon(c, "plus", .{ .size = 13, .color = fg });
            ui.text(c, "Add your own endpoint", .{ .size = 13, .color = fg });
            c.addA11y(add.index, .button, "Add your own endpoint", "", false, true);
            if (add.clicked()) openCustom(f);
            continue;
        }
        const p = shown.items[i];
        const row = ui.div(c).row().wFull().h(row_height).px(10).gap(8).itemsCenter().rounded(8).hover(x.row_hover).control();
        defer row.end();
        const picked = std.mem.eql(u8, p.id, f.selection());
        const t = c.animate(row.id(), 0x50524f, if (picked) 1 else 0, 20);
        if (t > 0.01) _ = row.bg(x.row_active.alpha(x.row_active.a * t));
        {
            const col = ui.div(c).column().grow().minW(0).gap(2);
            defer col.end();
            ui.text(c, p.name, .{ .size = 13, .truncate = .ellipsis });
            ui.text(c, about(c, app, p), .{ .size = 11, .color = th.muted, .truncate = .ellipsis });
        }
        // Only added providers ask the credential store.
        if (app.cfg.setting(p.id) != null) {
            const dot = if (app.connected(p)) th.success else x.faint;
            ui.div(c).size(7, 7).roundedFull().bg(dot).end();
        }
        if (row.clicked()) f.select(p.id);
    }
}

/// One line under a provider's name.
fn about(c: *ui.Context, app: *App, p: registry.Provider) []const u8 {
    if (p.cli != .none) return if (app.program(p).len > 0) "Installed" else "Not installed";
    var stated = quotas.summary(c, p.quota);
    for (p.models) |m| {
        if (stated.len == 0 and m.free) stated = quotas.summary(c, m.quota);
    }
    if (stated.len > 0) return c.print("{s}{s}", .{ stated, if (p.keyless) " · no key" else "" });
    return c.print("{s}{s}", .{ catalog.tierName(p.tier), if (p.keyless) " · no key" else "" });
}

/// With nothing chosen: what this screen is for.
fn overview(c: *ui.Context, app: *App, f: *Forms) void {
    _ = app;
    const th = c.theme;
    const d = ui.div(c).column().sizeFull().center().px(32).gap(10);
    defer d.end();
    {
        const mark = ui.div(c).size(44, 44).center().roundedFull().bg(theme.extraOf(c).row_hover);
        defer mark.end();
        ui.icon(c, "network", .{ .size = 18, .color = th.muted });
    }
    ui.text(c, "Choose a provider", .{ .size = 15, .weight = .semibold });
    {
        const t = ui.div(c).column().maxW(420);
        defer t.end();
        ui.text(c, "Add the services you have access to. Clover rotates between the connected ones and moves on when one is out of quota. Free tiers change: each shows when its sources last checked it, and their terms apply to you.", .{ .size = 12.5, .color = th.muted, .wrap = true, .line_height = 18 });
    }
    if (widgets.iconTextButton(c, "plus", "Add your own endpoint", .secondary)) openCustom(f);
}

fn openCustom(f: *Forms) void {
    f.custom_open = true;
    f.custom_name.focus();
}

/// The form for an OpenAI-compatible endpoint of one's own.
pub fn dialogs(c: *ui.Context, app: *App, f: *Forms) void {
    const d = widgets.dialog(c, "custom-dialog", &f.custom_open, "Add your own endpoint", "Any OpenAI-compatible API: a server on this computer, or a service of yours.", 480) orelse return;
    _ = widgets.labeled(c, "Name", &f.custom_name, "My server", false);
    _ = widgets.labeled(c, "Base URL", &f.custom_url, "https://example.com/v1", false);
    _ = ui.checkbox(c, "Needs no key", &f.custom_keyless);
    widgets.formError(c, app);
    switch (widgets.actions(c, "Add endpoint")) {
        .ok => if (addCustom(app, f)) {
            f.custom_open = false;
        },
        .cancel => f.custom_open = false,
        .none => {},
    }
    _ = d.end();
}

fn addCustom(app: *App, f: *Forms) bool {
    const name = std.mem.trim(u8, f.custom_name.text(), " ");
    var url = std.mem.trim(u8, f.custom_url.text(), " ");
    url = std.mem.trimEnd(u8, url, "/");
    if (name.len == 0) return fail(app, "Give the endpoint a name.");
    @import("../core/net.zig").checkUrl(url) catch return fail(app, "The URL must be https, or http to this computer.");
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const id = std.fmt.allocPrint(a, "custom-{s}", .{util.newId(app.io, a) catch return false}) catch return false;
    var list_: std.ArrayList(@import("../core/config.zig").CustomProvider) = .empty;
    list_.appendSlice(a, app.cfg.value.custom) catch return false;
    list_.append(a, .{ .id = id, .name = name, .base_url = url, .keyless = f.custom_keyless }) catch return false;
    var v = app.cfg.value;
    v.custom = list_.items;
    app.cfg.commit(v) catch |e| {
        app.failed("Could not save", e);
        return false;
    };
    if (f.custom_keyless) {
        app.enableProvider(id, true);
        if (registry.find(app.cfg.value, id)) |p| app.tasks.discover(app, p);
    }
    f.select(id);
    f.custom_name.clear();
    f.custom_url.clear();
    app.banner.clearRetainingCapacity();
    return true;
}

fn fail(app: *App, why: []const u8) bool {
    app.setBanner(why);
    return false;
}

fn removeCustom(app: *App, f: *Forms, id: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    app.removeKey(id);
    var v = app.cfg.value;
    var custom: std.ArrayList(@import("../core/config.zig").CustomProvider) = .empty;
    for (v.custom) |p| if (!std.mem.eql(u8, p.id, id)) custom.append(a, p) catch return;
    var settings: std.ArrayList(@import("../core/config.zig").ProviderSetting) = .empty;
    for (v.providers) |p| if (!std.mem.eql(u8, p.id, id)) settings.append(a, p) catch return;
    v.custom = custom.items;
    v.providers = settings.items;
    f.selected_len = 0;
    app.cfg.commit(v) catch |e| app.failed("Could not save", e);
}

fn detail(c: *ui.Context, app: *App, f: *Forms, p: registry.Provider, narrow: bool) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    ui.key(c, p.id);
    const page = widgets.Page.begin(c, "detail");
    defer page.end();
    {
        const head = ui.div(c).row().wFull().pt(4).pb(4).gap(10).itemsCenter();
        defer head.end();
        // Only a narrow window has the list behind the details.
        if (narrow and widgets.iconButton(c, "chevron.left", "All providers", false)) f.selected_len = 0;
        const name = ui.div(c).column().grow().minW(0).gap(6);
        defer name.end();
        ui.text(c, p.name, .{ .size = 18, .weight = .semibold, .wrap = true });
        const tags = ui.div(c).row().gap(6).itemsCenter();
        defer tags.end();
        widgets.tag(c, if (p.cli != .none) "Installed agent" else catalog.tierName(p.tier), if (p.tier == .permanent or p.tier == .local) th.success else x.warning);
        if (p.keyless and p.cli == .none) widgets.tag(c, "No key needed", th.accent);
        if (p.card) widgets.tag(c, "Card required", th.danger);
    }
    const where = if (p.cli != .none) app.program(p) else p.base_url;
    if (where.len > 0) ui.text(c, where, .{ .size = 12, .family = theme.mono, .color = th.muted, .wrap = true });

    connection(c, app, f, p);
    if (app.cfg.setting(p.id) != null) rotation(c, app, p);
    models(c, app, f, p);
    listing(c, p);

    for (app.cfg.value.custom) |cp| if (std.mem.eql(u8, cp.id, p.id)) {
        widgets.section(c, "Endpoint");
        const g = widgets.group(c);
        defer g.end();
        const r = widgets.settingRow(c, "Remove this endpoint", "Its key is deleted from the credential store.", true);
        defer r.end();
        if (widgets.iconTextButton(c, "trash", "Remove", .danger)) removeCustom(app, f, p.id);
    };
}

/// What the public lists say about it, and how sure that is.
fn listing(c: *ui.Context, p: registry.Provider) void {
    if (p.limits.len == 0 and !p.quota.any() and p.verified.len == 0) return;
    widgets.section(c, "Free tier, as listed");
    const g = widgets.group(c);
    defer g.end();
    var first = true;
    if (p.quota.any()) {
        widgets.row(c, "Limits", .{ .detail = c.print("{s}{s}", .{ quotas.summary(c, p.quota), if (p.quota.shared) " (all models together)" else "" }), .mono = true, .first = first }).end();
        first = false;
    }
    if (p.limits.len > 0) {
        widgets.row(c, "Terms", .{ .detail = p.limits, .first = first }).end();
        first = false;
    }
    if (p.verified.len > 0) widgets.row(c, "Sources", .{ .detail = c.print("Listed by {d} source{s}, last checked by them {s}. Not verified by Clover; see data/providers.json.", .{ p.sources, if (p.sources == 1) "" else "s", p.verified }), .first = first }).end();
}

fn connection(c: *ui.Context, app: *App, f: *Forms, p: registry.Provider) void {
    const th = c.theme;
    const added = app.cfg.setting(p.id);
    widgets.section(c, "Connection");
    ui.key(c, "connection");
    const g = widgets.group(c);
    defer g.end();
    if (p.cli != .none) return agentConnection(c, app, p);
    if (p.keyless) {
        const on = added != null and added.?.enabled;
        const r = widgets.settingRow(c, if (on) "Connected" else "No key needed", if (on) "Your prompts are sent to this service." else "Connecting lets rotation send your prompts to this service.", true);
        defer r.end();
        if (widgets.button(c, if (on) "Disconnect" else "Connect", if (on) .secondary else .primary)) {
            app.enableProvider(p.id, !on);
            if (!on) app.tasks.discover(app, p);
        }
        return;
    }
    const has = app.hasKey(p.id);
    {
        const r = widgets.row(c, "API key", .{
            .detail = "Kept only in the system credential store.",
            .first = true,
            .status = if (has) "Saved" else "Not set",
            .status_color = if (has) th.success else null,
        });
        defer r.end();
        // The catalogue comes from other people's lists: only a web page is
        // handed to the system to open.
        if (std.mem.startsWith(u8, p.key_url, "https://") and widgets.iconTextButton(c, "globe", "Get a key", .ghost)) _ = nanoui.shell.openUrl(p.key_url);
        if (has and widgets.button(c, "Remove", .ghost)) app.removeKey(p.id);
    }
    {
        widgets.rule(c);
        const r = ui.div(c).row().wFull().px(16).py(12).gap(8).itemsCenter();
        defer r.end();
        const entry = widgets.field(c, &f.key, if (has) "Paste a new key to replace it" else "Paste your API key", true);
        if (widgets.button(c, "Save", .primary) or entry.submitted) {
            if (app.saveKey(p.id, f.key.text())) {
                f.wipeKey();
                app.tasks.discover(app, p);
            }
        }
    }
    if (std.mem.eql(u8, p.id, "openrouter")) {
        const status = app.tasks.status.getPtr(.sign_in);
        const said = status.about("openrouter");
        const r = widgets.row(c, "Sign in with OpenRouter", .{ .detail = "Get a key without copying one: OpenRouter asks you in the browser.", .status = said orelse "", .status_color = if (status.ok) null else th.danger });
        defer r.end();
        if (app.tasks.flow != null) {
            if (widgets.button(c, "Cancel", .secondary)) app.tasks.cancelSignIn();
        } else if (widgets.button(c, "Sign in", .secondary)) {
            const url = app.tasks.signIn(c.alloc()) catch |e| return app.failed("Could not start the sign-in", e);
            _ = nanoui.shell.openUrl(url);
        }
    }
}

fn agentConnection(c: *ui.Context, app: *App, p: registry.Provider) void {
    const added = app.cfg.setting(p.id);
    const on = added != null and added.?.enabled;
    const there = app.program(p).len > 0;
    if (!there) {
        const r = widgets.settingRow(c, "Not found", c.print("`{s}` is not on this computer. Install it, sign in with it once in a terminal, then look again.", .{cli.executable(p.cli)}), true);
        defer r.end();
        if (widgets.button(c, "Look again", .secondary)) app.findAgents();
        return;
    }
    {
        const r = widgets.settingRow(c, if (on) "Connected" else "Installed", "Its own sign-in and limits apply. It works in the project folder under the same permission mode.", true);
        defer r.end();
        if (widgets.button(c, if (on) "Disconnect" else "Connect", if (on) .secondary else .primary)) {
            app.enableProvider(p.id, !on);
            if (!on) app.tasks.discover(app, p);
        }
    }
    widgets.settingRow(c, "How Clover runs it", c.print("One {s} for all chats, closed after 2 idle minutes. It gets only the MCP servers and skills set up in Clover, and its sessions appear in its own history.", .{cli.name(p.cli)}), false).end();
}

fn rotation(c: *ui.Context, app: *App, p: registry.Provider) void {
    const th = c.theme;
    var s = app.cfg.setting(p.id).?;
    var position: usize = 0;
    for (app.cfg.value.providers, 0..) |o, i| if (std.mem.eql(u8, o.id, p.id)) {
        position = i;
    };
    widgets.section(c, "Rotation");
    ui.key(c, "rotation");
    const g = widgets.group(c);
    defer g.end();
    {
        const r = widgets.settingRow(c, "Use in rotation", "Answers when the providers before it cannot.", true);
        defer r.end();
        if (ui.toggle(c, "", &s.enabled)) app.enableProvider(p.id, s.enabled);
    }
    {
        const r = widgets.settingRow(c, "Order", c.print("Position {d} of {d}", .{ position + 1, app.cfg.value.providers.len }), false);
        defer r.end();
        if (widgets.iconButton(c, "chevron.up", "Earlier", false)) app.cfg.moveProvider(p.id, true) catch |e| app.failed("Could not save", e);
        if (widgets.iconButton(c, "chevron.down", "Later", false)) app.cfg.moveProvider(p.id, false) catch |e| app.failed("Could not save", e);
    }
    const health = app.route.status(p.id);
    const now = util.nowSec(app.io);
    // "Resting 12 s" counts down while it shows.
    if (health.until > now) c.frameIn(1);
    if (health.blocked or health.until > now or health.why().len > 0) {
        const r = widgets.row(c, if (health.blocked) "Key refused" else if (health.until > now) c.print("Resting {d} s", .{health.until - now}) else "Last problem", .{ .detail = c.alloc().dupe(u8, health.why()) catch "", .status_color = th.danger });
        defer r.end();
        if ((health.blocked or health.until > now) and widgets.button(c, "Retry now", .secondary)) app.route.reset(p.id);
    }
}

fn models(c: *ui.Context, app: *App, f: *Forms, p: registry.Provider) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const all = app.modelsOf(p);
    const listed = app.models_listed;
    if (widgets.sectionWith(c, c.print("Models · {d}", .{all.len}), "arrow.clockwise", "Discover")) app.tasks.discover(app, p);
    ui.key(c, "models");
    const card = widgets.group(c);
    defer card.end();
    const chosen = if (app.cfg.setting(p.id)) |s| s.model else "";
    {
        const top = ui.div(c).column().wFull().px(16).pt(12).pb(10).gap(8);
        defer top.end();
        _ = widgets.field(c, &f.model_search, "Filter models", false);
        const status = app.tasks.status.getPtr(.discover);
        const said = status.about(p.id);
        const source: []const u8 = if (p.cli != .none) "Offered by the agent." else if (listed) "Listed by the provider." else "Named by the sources; Discover asks the provider.";
        const how: []const u8 = if (chosen.len == 0 and p.cli != .none) "Rotation uses the agent's own default; choose one to always use it." else if (chosen.len == 0) "Rotation picks free models by itself; choose one to always use it." else "Rotation uses the chosen one; choose it again to go back to automatic.";
        ui.text(c, said orelse c.print("{s} {s}", .{ source, how }), .{ .size = 12, .color = if (said != null and !status.ok) th.danger else th.muted, .wrap = true });
    }
    widgets.rule(c);
    var matching: std.ArrayList(registry.Entry) = .empty;
    // Free ones first.
    for ([_]bool{ true, false }) |free| {
        for (all) |m| if (m.free == free and widgets.contains(m.id, f.model_search.text())) matching.append(c.alloc(), m) catch break;
    }
    if (matching.items.len == 0) {
        widgets.empty(c, "cube", "No models match", "");
        return;
    }
    var pick: ?[]const u8 = null;
    {
        const height: f32 = @as(f32, @floatFromInt(@min(matching.items.len, 7))) * model_row;
        var rows = ui.list(c, .{ .count = matching.items.len, .row_height = model_row, .height = .{ .px = height } });
        defer rows.end();
        while (rows.next()) |i| {
            const entry = matching.items[i];
            const m = entry.id;
            const row = ui.div(c).row().wFull().h(model_row).px(16).gap(8).itemsCenter().hover(x.row_hover).control();
            defer row.end();
            {
                const name = ui.div(c).column().grow().minW(0).gap(2);
                defer name.end();
                ui.text(c, m, .{ .size = 12.5, .family = theme.mono, .truncate = .middle });
                const stated = quotas.summary(c, entry.quota);
                if (stated.len > 0) ui.text(c, stated, .{ .size = 11, .family = theme.mono, .color = th.muted, .truncate = .ellipsis });
            }
            if (entry.free) widgets.tag(c, "free", th.success);
            const context = entry.context;
            if (context > 0) ui.text(c, c.print("{s} ctx", .{widgets.short(c, context)}), .{ .size = 11, .family = theme.mono, .color = x.faint });
            if (std.mem.eql(u8, m, chosen)) ui.icon(c, "checkmark", .{ .size = 11, .color = th.accent });
            if (row.clicked()) pick = m;
        }
    }
    if (pick) |m| {
        var s = app.cfg.setting(p.id) orelse @import("../core/config.zig").ProviderSetting{ .id = p.id, .enabled = p.keyless };
        s.model = if (std.mem.eql(u8, m, chosen)) "" else m;
        app.cfg.putProvider(s) catch |e| app.failed("Could not save", e);
    }
}
