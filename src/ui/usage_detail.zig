//! One provider's usage: its figures for the period, a chart by model, each
//! limit as a gauge with when it resets, and its models in a table.
const std = @import("std");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const charts = @import("charts.zig");
const data = @import("usage_data.zig");
const limits = @import("usage_limits.zig");
const screen = @import("usage.zig");
const registry = @import("../core/registry.zig");
const usage = @import("../core/usage.zig");
const util = @import("../core/util.zig");
const App = @import("../app.zig").App;

pub fn view(c: *ui.Context, app: *App, st: *screen.State, id: []const u8) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const page = widgets.Page.beginWidth(c, "usage-detail", 960);
    defer page.end();
    const now = util.nowSec(app.io);
    const today = usage.dayOf(now);
    const narrow = c.size.w < widgets.narrow;
    const p = registry.find(app.cfg.value, id);
    const name = if (p) |known| known.name else id;
    const health = app.route.status(id);

    {
        const head = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer head.end();
        if (widgets.iconButton(c, "chevron.left", "All providers", false)) {
            st.open_len = 0;
            c.changed = true;
        }
        ui.text(c, name, .{ .size = 17, .weight = .semibold, .truncate = .ellipsis });
        if (health.blocked) widgets.tag(c, "Key refused", th.danger) else if (health.until > now) widgets.tag(c, "Resting", x.warning);
    }
    screen.toolbar(c, st, c.print("What Clover sent to {s}, by UTC day.", .{name}));

    app.ledger.mutex.lockUncancelable(app.io);
    const by_model = data.summarize(c.alloc(), app.ledger.rows.items, today, st.days(), st.chartMetric(), id, .model, 4) catch null;
    const models = data.summarize(c.alloc(), app.ledger.rows.items, today, st.days(), .requests, id, .model, 0) catch null;
    app.ledger.mutex.unlock(app.io);
    const s = by_model orelse return;

    const vs = c.print("vs previous {d} days", .{st.days()});
    const rate = if (s.total.requests > 0) @as(f64, @floatFromInt(s.total.errors)) * 100 / @as(f64, @floatFromInt(s.total.requests)) else 0;
    screen.statGrid(c, &.{
        .{ .label = "Requests", .value = widgets.short(c, s.total.requests), .now = s.total.requests, .before = s.before.requests, .note = vs },
        .{ .label = "Tokens reported", .value = widgets.short(c, s.total.tokens), .now = s.total.tokens, .before = s.before.tokens, .note = vs },
        .{ .label = "Tokens estimated", .value = c.print("~{s}", .{widgets.short(c, s.total.estimated)}), .note = "where it sent no count" },
        .{ .label = "Failed", .value = widgets.short(c, s.total.errors), .note = c.print("{d:.1}% of requests", .{rate}), .bad = s.total.errors > 0 },
    }, narrow);

    if (health.why().len > 0) {
        const box = ui.div(c).row().wFull().px(14).py(10).gap(8).itemsCenter().rounded(10).bg(th.danger.alpha(0.08));
        defer box.end();
        ui.icon(c, "exclamationmark.triangle", .{ .size = 13, .color = th.danger });
        const words = ui.div(c).column().grow().minW(0);
        defer words.end();
        ui.text(c, c.alloc().dupe(u8, health.why()) catch "", .{ .size = 12, .color = th.danger, .wrap = true });
    }

    widgets.section(c, "Limits");
    limitGrid(c, app, id, now, narrow);
    if (p) |known| if (known.limits.len > 0) {
        const note = ui.div(c).wFull().px(4).pt(2);
        defer note.end();
        ui.text(c, known.limits, .{ .size = 12, .color = th.muted, .wrap = true });
    };

    {
        const card = widgets.card(c);
        defer card.end();
        _ = card.p(16).gap(14);
        ui.text(c, if (st.chartMetric() == .requests) "Requests by day, by model" else "Tokens by day, by model", .{ .size = 13, .weight = .semibold });
        if (s.total.of(st.chartMetric()) == 0) {
            ui.text(c, "Nothing sent in this period.", .{ .size = 12, .color = th.muted });
        } else {
            charts.legend(c, s);
            charts.bars(c, &s, 130);
        }
    }

    widgets.section(c, "Models");
    if (models) |m| modelTable(c, m, narrow);

    if (std.mem.eql(u8, id, "openrouter")) if (p) |known| {
        const row = ui.div(c).row().wFull().gap(8).itemsCenter().pt(8);
        defer row.end();
        if (widgets.button(c, "Refresh account", .secondary)) app.tasks.account(app, known);
        const status = app.tasks.status.getPtr(.account);
        if (!status.ok) if (status.about(id)) |t| ui.text(c, t, .{ .size = 12, .color = th.danger });
    };
    if (app.ledger.quota(id)) |q| {
        const foot = ui.div(c).column().wFull().px(4).pt(8).gap(2);
        defer foot.end();
        if (q.account.len > 0) ui.text(c, c.print("Account: {s}", .{q.account}), .{ .size = 12, .color = th.muted, .wrap = true });
        if (q.seen > 0) ui.text(c, c.print("Last reported by the provider {s}", .{if (now - q.seen < 60) "just now" else c.print("{s} ago", .{widgets.ago(c, q.seen, now)})}), .{ .size = 11, .color = x.faint });
    }
}

/// Each limit as a gauge card, three across (two on a narrow window).
fn limitGrid(c: *ui.Context, app: *App, id: []const u8, now: i64, narrow: bool) void {
    const list = limits.of(c, app, id, now);
    if (list.len == 0) {
        const g = widgets.group(c);
        defer g.end();
        const p = registry.find(app.cfg.value, id);
        widgets.empty(c, "chart.bar.xaxis", "No limits known", if (p != null and p.?.cli != .none) "An installed agent's limits are your plan's; they show once it reports them." else "Neither the provider nor the public lists Clover read give a figure.");
        return;
    }
    const per_row: usize = if (narrow) 1 else if (c.size.w < 900) 2 else 3;
    const col = ui.div(c).column().wFull().gap(10);
    defer col.end();
    var i: usize = 0;
    while (i < list.len) : (i += per_row) {
        ui.keyInt(c, i);
        const row = ui.div(c).row().wFull().gap(10);
        defer row.end();
        for (i..i + per_row) |j| {
            ui.keyInt(c, j);
            // Empty cells keep the last row's cards the width of the rest.
            if (j >= list.len) {
                ui.div(c).w(0).grow().minW(0).end();
                continue;
            }
            gaugeCard(c, list[j], now);
        }
    }
}

fn gaugeCard(c: *ui.Context, l: limits.Limit, now: i64) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const card = ui.div(c).row().w(0).grow().minW(0).px(14).py(12).gap(12).itemsCenter().rounded(12).border(th.border).bg(th.surface);
    defer card.end();
    charts.gauge(c, l.share, charts.levelColor(c, l.share), 52, c.print("{d:.0}%", .{100 * l.share}));
    const words = ui.div(c).column().grow().minW(0).gap(2);
    defer words.end();
    {
        const top = ui.div(c).row().wFull().gap(6).itemsCenter();
        defer top.end();
        {
            const what = ui.div(c).column().grow().minW(0);
            defer what.end();
            ui.text(c, l.what, .{ .size = 12.5, .weight = .medium, .truncate = .ellipsis });
        }
        ui.text(c, limits.sourceName(l.source), .{ .size = 10, .color = x.faint });
    }
    ui.text(c, l.figure, .{ .size = 12, .family = theme.mono, .color = th.muted, .truncate = .ellipsis });
    {
        const line = ui.div(c).row().wFull().gap(4).itemsCenter();
        defer line.end();
        // An unused listed day needs no countdown (nor its frames).
        const unused_day = l.source == .listed and l.share == 0 and l.reset == .at;
        ui.text(c, if (unused_day) "restarts at 00:00 UTC" else screen.resetText(c, l.reset, now), .{ .size = 11, .color = x.faint, .truncate = .ellipsis });
    }
}

/// The provider's models in the period: requests, failures and tokens.
fn modelTable(c: *ui.Context, s: data.Summary, narrow: bool) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const g = widgets.group(c);
    defer g.end();
    if (s.series.len == 0) return widgets.empty(c, "cpu", "No model answered in this period", "");
    const cols = [_][]const u8{ "Requests", "Failed", "Tokens", "Estimated" };
    const shown: usize = if (narrow) 2 else cols.len;
    {
        const head = ui.div(c).row().wFull().h(34).px(14).gap(12).itemsCenter();
        defer head.end();
        {
            const name = ui.div(c).column().grow().minW(0);
            defer name.end();
            ui.text(c, "Model", .{ .size = 11, .weight = .medium, .color = x.faint });
        }
        for (cols[0..shown]) |h| {
            ui.key(c, h);
            const cell = ui.div(c).w(84).row().justifyEnd();
            defer cell.end();
            ui.text(c, h, .{ .size = 11, .weight = .medium, .color = x.faint });
        }
    }
    for (s.series) |m| {
        ui.key(c, m.name);
        widgets.rule(c);
        const row = ui.div(c).row().wFull().h(38).px(14).gap(12).itemsCenter();
        defer row.end();
        {
            const name = ui.div(c).column().grow().minW(0);
            defer name.end();
            ui.text(c, m.name, .{ .size = 12.5, .family = theme.mono, .truncate = .middle });
        }
        const values = [_][]const u8{
            widgets.short(c, m.sum.requests),
            widgets.short(c, m.sum.errors),
            widgets.short(c, m.sum.tokens),
            c.print("~{s}", .{widgets.short(c, m.sum.estimated)}),
        };
        for (values[0..shown], 0..) |v, j| {
            ui.keyInt(c, 10 + j);
            const cell = ui.div(c).w(84).row().justifyEnd();
            defer cell.end();
            ui.text(c, v, .{ .size = 12, .family = theme.mono, .tabular = true, .color = if (j == 1 and m.sum.errors > 0) th.danger else th.text });
        }
    }
}
