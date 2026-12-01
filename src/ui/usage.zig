//! Usage and quota. Counts a provider reported and Clover's estimates are
//! shown apart; quota figures are the provider's own, or absent.
const std = @import("std");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const registry = @import("../core/registry.zig");
const usage = @import("../core/usage.zig");
const util = @import("../core/util.zig");
const quotas = @import("quota.zig");
const catalog = @import("../catalog/catalog.zig");
const App = @import("../app.zig").App;

const Total = struct {
    requests: u64 = 0,
    errors: u64 = 0,
    tokens: u64 = 0,
    estimated: u64 = 0,

    fn add(t: *Total, r: usage.Row) void {
        t.requests += r.requests;
        t.errors += r.errors;
        t.tokens += r.tokens_in + r.tokens_out;
        t.estimated += r.est_in + r.est_out;
    }
};

const days = 14;

pub fn view(c: *ui.Context, app: *App) void {
    const th = c.theme;
    const page = widgets.Page.begin(c, "usage");
    defer page.end();
    widgets.heading(c, "Usage", "Counted on this computer, in UTC days. Reported tokens come from providers; estimates (marked ~) are Clover's guess where a provider sent none. Free-tier limits are as public lists state them and may be out of date; a provider's own figures are marked as reported.");

    const today = usage.dayOf(util.nowSec(app.io));
    var now: Total = .{};
    var month: Total = .{};
    var daily: [days]u64 = @splat(0);
    var ids: std.ArrayList([]const u8) = .empty;
    app.ledger.mutex.lockUncancelable(app.io);
    for (app.ledger.rows.items) |r| {
        if (r.day == today) now.add(r);
        if (r.day > today - 30) month.add(r);
        const age = today - r.day;
        if (age >= 0 and age < days) daily[@intCast(days - 1 - age)] += r.requests;
        if (r.day > today - 30) for (ids.items) |id| {
            if (std.mem.eql(u8, id, r.provider)) break;
        } else ids.append(c.alloc(), c.alloc().dupe(u8, r.provider) catch "") catch {};
    }
    app.ledger.mutex.unlock(app.io);
    for (app.cfg.value.providers) |s| for (ids.items) |id| {
        if (std.mem.eql(u8, id, s.id)) break;
    } else ids.append(c.alloc(), s.id) catch {};

    {
        const row = ui.div(c).row().wFull().gap(10);
        defer row.end();
        stat(c, "Requests today", widgets.short(c, now.requests), c.print("{d} failed", .{now.errors}));
        stat(c, "Tokens today", widgets.short(c, now.tokens), c.print("+ ~{s} estimated", .{widgets.short(c, now.estimated)}));
        stat(c, "Requests, 30 days", widgets.short(c, month.requests), c.print("{d} failed", .{month.errors}));
        stat(c, "Tokens, 30 days", widgets.short(c, month.tokens), c.print("+ ~{s} estimated", .{widgets.short(c, month.estimated)}));
    }

    widgets.section(c, "REQUESTS, LAST 14 DAYS");
    {
        const card = widgets.card(c);
        defer card.end();
        var top: u64 = 1;
        for (daily) |n| top = @max(top, n);
        const chart = ui.div(c).row().wFull().h(90).gap(6).itemsEnd();
        defer chart.end();
        for (daily, 0..) |n, i| {
            ui.keyInt(c, i);
            const h: f32 = 2 + 72 * @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(top));
            const col = ui.div(c).column().grow().itemsCenter().justifyEnd().gap(4);
            defer col.end();
            if (n > 0) ui.text(c, widgets.short(c, n), .{ .size = 10, .family = theme.mono, .color = th.muted });
            ui.div(c).wFull().h(h).rounded(3).bg(if (n > 0) th.accent else th.track).end();
        }
    }

    widgets.section(c, "BY PROVIDER, LAST 30 DAYS");
    if (ids.items.len == 0) ui.text(c, "Nothing yet. Usage appears after your first answer.", .{ .size = 13, .color = th.muted });
    for (ids.items, 0..) |id, i| {
        ui.keyInt(c, i);
        provider(c, app, id, today);
    }
}

fn stat(c: *ui.Context, label: []const u8, value: []const u8, detail: []const u8) void {
    ui.key(c, label);
    const d = ui.div(c).column().grow().minW(0).p(12).gap(4).rounded(12).border(c.theme.border).bg(c.theme.surface);
    defer d.end();
    ui.text(c, label, .{ .size = 11.5, .color = c.theme.muted });
    ui.text(c, value, .{ .size = 24, .family = theme.mono, .weight = .medium, .tabular = true });
    ui.text(c, detail, .{ .size = 11, .family = theme.mono, .color = theme.extraOf(c).faint });
}

fn provider(c: *ui.Context, app: *App, id: []const u8, today: i32) void {
    const th = c.theme;
    var total: Total = .{};
    app.ledger.mutex.lockUncancelable(app.io);
    for (app.ledger.rows.items) |r| if (r.day > today - 30 and std.mem.eql(u8, r.provider, id)) total.add(r);
    app.ledger.mutex.unlock(app.io);
    const p = registry.find(app.cfg.value, id);
    const quota = app.ledger.quota(id);
    const health = app.route.status(id);
    const now = util.nowSec(app.io);

    const card = widgets.card(c);
    defer card.end();
    {
        const head = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer head.end();
        ui.text(c, if (p) |known| known.name else id, .{ .size = 14, .weight = .semibold });
        if (health.blocked) widgets.tag(c, "Key refused", th.danger) else if (health.until > now) widgets.tag(c, c.print("Resting {d} s", .{health.until - now}), theme.extraOf(c).warning);
        ui.spacer(c);
        ui.text(c, c.print("{d} req · {d} failed · {s} tok · ~{s} est", .{ total.requests, total.errors, widgets.short(c, total.tokens), widgets.short(c, total.estimated) }), .{ .size = 11.5, .family = theme.mono, .color = th.muted });
    }
    if (quota) |q| {
        meter(c, "Requests left", q.requests_left, q.requests_limit, q.requests_reset, now);
        meter(c, "Tokens left", q.tokens_left, q.tokens_limit, q.tokens_reset, now);
        quotas.planMeter(c, "Plan, short window", q.plan.session_used, q.plan.session_reset, now);
        quotas.planMeter(c, "Plan, long window", q.plan.week_used, q.plan.week_reset, now);
        if (q.account.len > 0) ui.text(c, c.print("Account: {s}", .{q.account}), .{ .size = 12, .color = th.muted, .wrap = true });
        if (q.requests_left >= 0 or q.tokens_left >= 0 or q.plan.session_used >= 0 or q.plan.week_used >= 0) ui.text(c, c.print("Reported by the provider {s}", .{if (now - q.seen < 60) "just now" else c.print("{s} ago", .{widgets.ago(c, q.seen, now)})}), .{ .size = 11, .color = theme.extraOf(c).faint });
    }
    if (p) |known| freeTier(c, app, known, now);
    if (health.why().len > 0) ui.text(c, c.alloc().dupe(u8, health.why()) catch "", .{ .size = 12, .color = th.danger, .wrap = true });
    if (std.mem.eql(u8, id, "openrouter")) if (p) |known| {
        const row = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer row.end();
        if (widgets.button(c, "Refresh account", .secondary)) app.tasks.account(app, known);
        const status = app.tasks.status.getPtr(.account);
        if (!status.ok) if (status.about(id)) |t| ui.text(c, t, .{ .size = 12, .color = th.danger });
    };
}

/// What the free tier allows and how much of it Clover has used.
fn freeTier(c: *ui.Context, app: *App, p: registry.Provider, now: i64) void {
    const faint = theme.extraOf(c).faint;
    // Shown once the account is, so its limits are known before any use.
    var stated = p.quota.any();
    if (p.quota.any()) quotas.meters(c, if (p.quota.shared) "All models together" else "Each model (counted here across all)", p.quota, app.ledger.counted(p.id, "", now));

    // Models with their own figures: those used lately, else the first one.
    var shown: usize = 0;
    var first: ?catalog.Model = null;
    for (p.models) |m| {
        if (!m.quota.any() or shown == 4) continue;
        if (first == null and m.free) first = m;
        const used = app.ledger.counted(p.id, m.id, now);
        if (used.rpmo == 0) continue;
        quotas.meters(c, m.id, m.quota, if (m.quota.shared) app.ledger.counted(p.id, "", now) else used);
        shown += 1;
    }
    if (shown == 0) if (first) |m| quotas.meters(c, m.id, m.quota, app.ledger.counted(p.id, if (m.quota.shared) "" else m.id, now));
    stated = stated or shown > 0 or first != null;
    if (p.limits.len > 0) ui.text(c, p.limits, .{ .size = 12, .color = c.theme.muted, .wrap = true });
    const note = if (p.cli != .none)
        "An installed agent: its limits are your plan's."
    else if (stated)
        "Limits as listed by public sources; the bars are what Clover sent from this computer."
    else if (p.limits.len > 0)
        "The sources give no figure per minute, day or month."
    else
        "No source Clover read states this provider's limits.";
    ui.text(c, note, .{ .size = 11, .color = faint, .wrap = true });
}

fn meter(c: *ui.Context, label: []const u8, left: i64, limit: i64, reset: i64, now: i64) void {
    if (left < 0) return;
    ui.key(c, label);
    const th = c.theme;
    const row = ui.div(c).row().wFull().gap(10).itemsCenter();
    defer row.end();
    {
        const name = ui.div(c).column().w(100);
        defer name.end();
        ui.text(c, label, .{ .size = 12, .color = th.muted });
    }
    if (limit > 0) ui.progress(c, @floatCast(std.math.clamp(@as(f64, @floatFromInt(left)) / @as(f64, @floatFromInt(limit)), 0, 1)), .{ .px = 220 });
    const figure = if (limit > 0) c.print("{d} of {d}", .{ left, limit }) else c.print("{d}", .{left});
    ui.text(c, figure, .{ .size = 12, .family = theme.mono });
    if (reset > now) ui.text(c, c.print("resets in {d} s", .{reset - now}), .{ .size = 11, .family = theme.mono, .color = theme.extraOf(c).faint });
}
