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
    if (f.custom_keyless) {
        app.enableProvider(id, true);
        if (registry.find(app.cfg.value, id)) |p| app.tasks.discover(app, p);
    }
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
        widgets.tag(c, if (p.cli != .none) "Installed agent" else catalog.tierName(p.tier), if (p.tier == .permanent or p.tier == .local) th.success else x.warning);
        if (p.keyless and p.cli == .none) widgets.tag(c, "No key needed", th.accent);
        if (p.card) widgets.tag(c, "Card required", th.danger);
    }
    const where = if (p.cli != .none) app.program(p) else p.base_url;
    if (where.len > 0) ui.text(c, where, .{ .size = 12, .family = theme.mono, .color = th.muted, .wrap = true });
    if (p.limits.len > 0) ui.text(c, p.limits, .{ .size = 13, .wrap = true, .line_height = 20 });
    if (p.quota.any()) ui.text(c, c.print("Free tier: {s}{s}", .{ quotas.summary(c, p.quota), if (p.quota.shared) " (all models together)" else "" }), .{ .size = 12, .family = theme.mono, .wrap = true });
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
    if (p.cli != .none) return agentConnection(c, app, p);
    if (p.keyless) {
        const on = added != null and added.?.enabled;
        ui.text(c, if (on) "Connected without a key. Your prompts are sent to this service." else "Needs no key. Connecting lets rotation send your prompts to this service.", .{ .size = 13, .wrap = true });
        const row = ui.div(c).row().wFull().justifyEnd();
        defer row.end();
        if (widgets.button(c, if (on) "Disconnect" else "Connect", if (on) .secondary else .primary)) {
            app.enableProvider(p.id, !on);
            if (!on) app.tasks.discover(app, p);
        }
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

fn agentConnection(c: *ui.Context, app: *App, p: registry.Provider) void {
    const added = app.cfg.setting(p.id);
    const on = added != null and added.?.enabled;
    const there = app.program(p).len > 0;
    const text = if (!there)
        c.print("`{s}` was not found on this computer. Install it, sign in with it once in a terminal, then look again.", .{cli.executable(p.cli)})
    else
        c.print("{s}Clover runs one {s} for all chats and closes it after 2 idle minutes. It gets only the MCP servers and skills set up in Clover, not your own. Its sessions appear in its own history. It works in the project folder under the same permission mode, and its own sign-in and limits apply.", .{ if (on) "Connected. " else "", cli.name(p.cli) });
    ui.text(c, text, .{ .size = 13, .wrap = true });
    const row = ui.div(c).row().wFull().gap(8).justifyEnd();
    defer row.end();
    if (!there) {
        if (widgets.button(c, "Look again", .secondary)) app.findAgents();
    } else if (widgets.button(c, if (on) "Disconnect" else "Connect", if (on) .secondary else .primary)) {
        app.enableProvider(p.id, !on);
        if (!on) app.tasks.discover(app, p);
    }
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
    widgets.section(c, c.print("MODELS · {d} {s}", .{ all.len, if (p.cli != .none) "offered by the agent" else if (listed) "listed by the provider" else "named by the sources; press Discover" }));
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
    ui.text(c, if (chosen.len == 0 and p.cli != .none) "Rotation uses the agent's own default. Choose a model to always use it." else if (chosen.len == 0) "Rotation picks free models automatically. Choose one to always use it here." else "Rotation uses the chosen model here. Choose it again to go back to automatic.", .{ .size = 12, .color = th.muted, .wrap = true });
    var matching: std.ArrayList(registry.Entry) = .empty;
    // Free ones first.
    for ([_]bool{ true, false }) |free| {
        for (all) |m| if (m.free == free and widgets.contains(m.id, f.model_search.text())) matching.append(c.alloc(), m) catch break;
    }
    if (matching.items.len == 0) return;
    var pick: ?[]const u8 = null;
    {
        const height: f32 = @as(f32, @floatFromInt(@min(matching.items.len, 7))) * model_row;
        var rows = ui.list(c, .{ .count = matching.items.len, .row_height = model_row, .height = .{ .px = height } });
        defer rows.end();
        while (rows.next()) |i| {
            const entry = matching.items[i];
            const m = entry.id;
            const row = ui.div(c).row().wFull().h(model_row).px(8).gap(8).itemsCenter().rounded(6).hover(x.row_hover).control();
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
