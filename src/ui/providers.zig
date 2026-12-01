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
const App = @import("../app.zig").App;
const Forms = @import("forms.zig").Forms;

const row_height = 44;
const filters = [_][]const u8{ "All", "Mine", "Free", "No key", "Local" };

pub fn view(c: *ui.Context, app: *App, f: *Forms) void {
    const th = c.theme;
    ui.key(c, "providers");
    const row = ui.div(c).row().sizeFull().itemsStretch();
    defer row.end();
    {
        const left = ui.div(c).column().w(310).hFull().px(10).gap(8).pt(6);
        defer left.end();
        {
            const box = ui.div(c).row().wFull().gap(8).itemsCenter();
            defer box.end();
            _ = widgets.field(c, &f.provider_search, c.print("Search {d} providers", .{registry.count(app.cfg.value)}), false);
        }
        _ = ui.segmented(c, &filters, &f.filter);
        list(c, app, f);
    }
    ui.div(c).w(1).hFull().bg(th.border).end();
    const right = ui.div(c).column().grow().minW(0).hFull();
    defer right.end();
    const selected = registry.find(app.cfg.value, f.selection());
    if (selected) |p| detail(c, app, f, p) else overview(c, app, f);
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
    var rows = ui.list(c, .{ .count = shown.items.len, .row_height = row_height, .gap = 2, .padding = .{ .bottom = 12 } });
    defer rows.end();
    while (rows.next()) |i| {
        const p = shown.items[i];
        const row = ui.div(c).row().wFull().h(row_height).px(10).gap(8).itemsCenter().rounded(8).hover(x.row_hover).control();
        defer row.end();
        if (std.mem.eql(u8, p.id, f.selection())) _ = row.bg(x.row_active);
        {
            const col = ui.div(c).column().grow().minW(0).gap(2);
            defer col.end();
            ui.text(c, p.name, .{ .size = 13, .truncate = .ellipsis });
            ui.text(c, c.print("{s}{s}", .{ catalog.tierName(p.tier), if (p.keyless) " · no key" else "" }), .{ .size = 11, .color = th.muted, .truncate = .ellipsis });
        }
        // Only added providers ask the credential store.
        if (app.cfg.setting(p.id) != null) {
            const dot = if (app.connected(p)) th.success else x.faint;
            ui.div(c).size(7, 7).roundedFull().bg(dot).end();
        }
        if (row.clicked()) f.select(p.id);
    }
}

fn overview(c: *ui.Context, app: *App, f: *Forms) void {
    const page = widgets.Page.begin(c, "overview");
    defer page.end();
    widgets.heading(c, "Providers", "Add the services you have access to. Clover rotates between the connected ones and moves on when one is out of quota. Free tiers change: each entry shows when its sources last checked it, and their terms apply to you.");
    widgets.section(c, "ADD YOUR OWN OPENAI-COMPATIBLE ENDPOINT");
    const card = widgets.card(c);
    defer card.end();
    _ = widgets.field(c, &f.custom_name, "Name", false);
    _ = widgets.field(c, &f.custom_url, "Base URL, e.g. https://example.com/v1", false);
    _ = ui.checkbox(c, "Needs no key", &f.custom_keyless);
    const row = ui.div(c).row().wFull().justifyEnd();
    defer row.end();
    if (widgets.button(c, "Add endpoint", .primary)) addCustom(app, f);
}

fn addCustom(app: *App, f: *Forms) void {
    const name = std.mem.trim(u8, f.custom_name.text(), " ");
    var url = std.mem.trim(u8, f.custom_url.text(), " ");
    url = std.mem.trimEnd(u8, url, "/");
    if (name.len == 0) return app.setBanner("Give the endpoint a name.");
    @import("../core/net.zig").checkUrl(url) catch return app.setBanner("The URL must be https, or http to this computer.");
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const id = std.fmt.allocPrint(a, "custom-{s}", .{util.newId(app.io, a) catch return}) catch return;
    var list_: std.ArrayList(@import("../core/config.zig").CustomProvider) = .empty;
    list_.appendSlice(a, app.cfg.value.custom) catch return;
    list_.append(a, .{ .id = id, .name = name, .base_url = url, .keyless = f.custom_keyless }) catch return;
    var v = app.cfg.value;
    v.custom = list_.items;
    app.cfg.commit(v) catch |e| return app.failed("Could not save", e);
    if (f.custom_keyless) app.enableProvider(id, true);
    f.select(id);
    f.custom_name.clear();
    f.custom_url.clear();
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

fn detail(c: *ui.Context, app: *App, f: *Forms, p: registry.Provider) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const page = widgets.Page.begin(c, p.id);
    defer page.end();
    {
        const head = ui.div(c).row().wFull().gap(10).itemsCenter();
        defer head.end();
        if (widgets.iconButton(c, "chevron.left", "Back to overview", false)) f.selected_len = 0;
        ui.text(c, p.name, .{ .size = 26, .family = theme.serif });
    }
    {
        const tags = ui.div(c).row().gap(6).itemsCenter();
        defer tags.end();
        widgets.tag(c, catalog.tierName(p.tier), if (p.tier == .permanent or p.tier == .local) th.success else x.warning);
        if (p.keyless) widgets.tag(c, "No key needed", th.accent);
        if (p.card) widgets.tag(c, "Card required", th.danger);
    }
    ui.text(c, p.base_url, .{ .size = 12, .family = theme.mono, .color = th.muted, .wrap = true });
    if (p.limits.len > 0) ui.text(c, p.limits, .{ .size = 13, .wrap = true, .line_height = 20 });
    if (p.verified.len > 0) ui.text(c, c.print("Listed by {d} source{s}, last checked by them {s}. Not verified by Clover; see data/providers.json.", .{ p.sources, if (p.sources == 1) "" else "s", p.verified }), .{ .size = 11.5, .color = x.faint, .wrap = true });

    connection(c, app, f, p);
    if (app.cfg.setting(p.id) != null) rotation(c, app, p);
    models(c, app, f, p);

    for (app.cfg.value.custom) |cp| if (std.mem.eql(u8, cp.id, p.id)) {
        const row = ui.div(c).row().wFull().justifyEnd().pt(12);
        defer row.end();
        if (widgets.iconTextButton(c, "trash", "Remove endpoint", .danger)) removeCustom(app, f, p.id);
    };
}

fn connection(c: *ui.Context, app: *App, f: *Forms, p: registry.Provider) void {
    const th = c.theme;
    const added = app.cfg.setting(p.id);
    widgets.section(c, "CONNECTION");
    ui.key(c, "connection");
    const card = widgets.card(c);
    defer card.end();
    if (p.keyless) {
        const on = added != null and added.?.enabled;
        ui.text(c, if (on) "Connected without a key. Your prompts are sent to this service." else "Needs no key. Connecting lets rotation send your prompts to this service.", .{ .size = 13, .wrap = true });
        const row = ui.div(c).row().wFull().justifyEnd();
        defer row.end();
        if (widgets.button(c, if (on) "Disconnect" else "Connect", if (on) .secondary else .primary)) app.enableProvider(p.id, !on);
        return;
    }
    const has = app.hasKey(p.id);
    ui.text(c, if (has) "A key is saved in the system credential store." else "Keys are kept only in the system credential store (Keychain, Credential Manager or Secret Service).", .{ .size = 13, .wrap = true, .color = if (has) th.success else th.text });
    const entry = widgets.field(c, &f.key, if (has) "Paste a new key to replace it" else "Paste your API key", true);
    {
        const row = ui.div(c).row().wFull().gap(8).justifyEnd().itemsCenter();
        defer row.end();
        // The catalogue comes from other people's lists: only a web page is
        // handed to the system to open.
        if (std.mem.startsWith(u8, p.key_url, "https://") and widgets.iconTextButton(c, "globe", "Get a key", .ghost)) _ = nanoui.shell.openUrl(p.key_url);
        ui.spacer(c);
        if (std.mem.eql(u8, p.id, "openrouter")) {
            if (app.tasks.flow != null) {
                if (widgets.button(c, "Cancel sign-in", .secondary)) app.tasks.cancelSignIn();
            } else if (widgets.button(c, "Sign in with OpenRouter", .secondary)) {
                const url = app.tasks.signIn(c.alloc()) catch |e| return app.failed("Could not start the sign-in", e);
                _ = nanoui.shell.openUrl(url);
            }
        }
        if (has and widgets.button(c, "Remove key", .danger)) app.removeKey(p.id);
        if (widgets.button(c, "Save key", .primary) or entry.submitted) {
            if (app.saveKey(p.id, f.key.text())) {
                f.wipeKey();
                app.tasks.discover(app, p);
            }
        }
    }
    const status = app.tasks.status.getPtr(.sign_in);
    if (std.mem.eql(u8, p.id, "openrouter")) if (status.about("openrouter")) |t| ui.text(c, t, .{ .size = 12, .color = if (status.ok) th.muted else th.danger, .wrap = true });
}

fn rotation(c: *ui.Context, app: *App, p: registry.Provider) void {
    const th = c.theme;
    var s = app.cfg.setting(p.id).?;
    var position: usize = 0;
    for (app.cfg.value.providers, 0..) |o, i| if (std.mem.eql(u8, o.id, p.id)) {
        position = i;
    };
    widgets.section(c, "ROTATION");
    ui.key(c, "rotation");
    const card = widgets.card(c);
    defer card.end();
    if (widgets.toggleRow(c, "Use in rotation", c.print("Position {d} of {d}", .{ position + 1, app.cfg.value.providers.len }), &s.enabled)) app.enableProvider(p.id, s.enabled);
    {
        const row = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer row.end();
        if (widgets.iconTextButton(c, "chevron.up", "Earlier", .secondary)) app.cfg.moveProvider(p.id, true) catch |e| app.failed("Could not save", e);
        if (widgets.iconTextButton(c, "chevron.down", "Later", .secondary)) app.cfg.moveProvider(p.id, false) catch |e| app.failed("Could not save", e);
        ui.spacer(c);
        const health = app.route.status(p.id);
        const now = util.nowSec(app.io);
        if (health.blocked or health.until > now) {
            ui.text(c, if (health.blocked) "Key refused" else c.print("Resting {d} s", .{health.until - now}), .{ .size = 12, .color = th.danger });
            if (widgets.button(c, "Retry now", .secondary)) app.route.reset(p.id);
        }
    }
    const health = app.route.status(p.id);
    if (health.why().len > 0) ui.text(c, c.alloc().dupe(u8, health.why()) catch "", .{ .size = 12, .color = th.muted, .wrap = true });
}

fn models(c: *ui.Context, app: *App, f: *Forms, p: registry.Provider) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const all = app.modelsOf(p);
    const listed = app.models_listed;
    widgets.section(c, c.print("MODELS · {d} {s}", .{ all.len, if (listed) "listed by the provider" else "named by the sources" }));
    ui.key(c, "models");
    const card = widgets.card(c);
    defer card.end();
    const chosen = if (app.cfg.setting(p.id)) |s| s.model else "";
    {
        const row = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer row.end();
        _ = widgets.field(c, &f.model_search, "Filter models", false);
        if (widgets.iconTextButton(c, "arrow.clockwise", "Discover", .secondary)) app.tasks.discover(app, p);
    }
    const status = app.tasks.status.getPtr(.discover);
    if (status.about(p.id)) |t| ui.text(c, t, .{ .size = 12, .color = if (status.ok) th.muted else th.danger, .wrap = true });
    ui.text(c, if (chosen.len == 0) "Rotation picks free models automatically. Choose one to always use it here." else "Rotation uses the chosen model here. Choose it again to go back to automatic.", .{ .size = 12, .color = th.muted, .wrap = true });
    var matching: std.ArrayList([]const u8) = .empty;
    for (all) |m| if (widgets.contains(m, f.model_search.text())) matching.append(c.alloc(), m) catch break;
    if (matching.items.len == 0) return;
    var pick: ?[]const u8 = null;
    {
        const height: f32 = @as(f32, @floatFromInt(@min(matching.items.len, 9))) * 30;
        var rows = ui.list(c, .{ .count = matching.items.len, .row_height = 30, .height = .{ .px = height } });
        defer rows.end();
        while (rows.next()) |i| {
            const m = matching.items[i];
            const row = ui.div(c).row().wFull().h(30).px(8).gap(8).itemsCenter().rounded(6).hover(x.row_hover).control();
            defer row.end();
            {
                const name = ui.div(c).column().grow().minW(0);
                defer name.end();
                ui.text(c, m, .{ .size = 12.5, .family = theme.mono, .truncate = .middle });
            }
            const context = for (p.models) |known| {
                if (std.mem.eql(u8, known.id, m)) break known.context;
            } else 0;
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
