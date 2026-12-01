//! Usage, as dashboards such as OpenAI's and OpenRouter's lay it out: a few
//! headline figures, one chart by day, what resets next, then one row per
//! provider that opens its own page (`usage_detail.zig`). Counts a provider
//! reported and Clover's estimates are kept apart; limits say where their
//! figures come from.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const charts = @import("charts.zig");
const data = @import("usage_data.zig");
const limits = @import("usage_limits.zig");
const detail = @import("usage_detail.zig");
const registry = @import("../core/registry.zig");
const usage = @import("../core/usage.zig");
const util = @import("../core/util.zig");
const App = @import("../app.zig").App;

/// What the screen remembers: the period, what the chart counts, and the
/// provider whose page is open.
pub const State = struct {
    range: ?usize = 1,
    metric: ?usize = 0,
    open: [96]u8 = undefined,
    open_len: usize = 0,

    pub fn opened(s: *const State) ?[]const u8 {
        return if (s.open_len > 0) s.open[0..s.open_len] else null;
    }

    pub fn openProvider(s: *State, id: []const u8) void {
        const n = @min(id.len, s.open.len);
        @memcpy(s.open[0..n], id[0..n]);
        s.open_len = n;
    }

    pub fn days(s: *const State) usize {
        return ranges[s.range orelse 1];
    }

    pub fn chartMetric(s: *const State) data.Metric {
        return if ((s.metric orelse 0) == 1) .tokens else .requests;
    }
};

const ranges = [_]usize{ 7, 30, 90 };
const range_names = [_][]const u8{ "Last 7 days", "Last 30 days", "Last 90 days" };

pub fn view(c: *ui.Context, app: *App, st: *State) void {
    if (st.opened()) |id| return detail.view(c, app, st, id);
    const page = widgets.Page.beginWidth(c, "usage", 960);
    defer page.end();
    const now = util.nowSec(app.io);
    const today = usage.dayOf(now);
    const narrow = c.size.w < widgets.narrow;

    app.ledger.mutex.lockUncancelable(app.io);
    const by_provider = data.summarize(c.alloc(), app.ledger.rows.items, today, st.days(), st.chartMetric(), null, .provider, 4) catch null;
    const every = data.summarize(c.alloc(), app.ledger.rows.items, today, st.days(), .requests, null, .provider, 0) catch null;
    const by_model = data.summarize(c.alloc(), app.ledger.rows.items, today, st.days(), st.chartMetric(), null, .model, 0) catch null;
    app.ledger.mutex.unlock(app.io);
    const s = by_provider orelse return;
    // The chart names providers as people know them.
    for (s.series) |*x| if (registry.find(app.cfg.value, x.name)) |p| {
        x.name = p.name;
    };

    toolbar(c, st, "What Clover sent from this computer, by UTC day.");
    headline(c, s, st.days(), narrow, app);

    {
        const card = widgets.card(c);
        defer card.end();
        _ = card.p(16).gap(14);
        {
            const head = ui.div(c).row().wFull().itemsCenter().gap(8);
            defer head.end();
            ui.text(c, if (st.chartMetric() == .requests) "Requests by day" else "Tokens by day (estimates included)", .{ .size = 13, .weight = .semibold });
            ui.spacer(c);
            _ = kit.select(c, "usage-metric", &.{ "Requests", "Tokens" }, &st.metric, .{ .width = 120 });
        }
        if (s.total.of(st.chartMetric()) == 0) {
            widgets.empty(c, "chart.bar.xaxis", "Nothing in this period", "Usage appears after your first answer.");
        } else {
            charts.legend(c, s);
            charts.bars(c, &s, 150);
        }
    }

    {
        // Two cards side by side, one above the other on a narrow window.
        const pair = if (narrow) ui.div(c).column().wFull().gap(10) else ui.div(c).row().wFull().gap(10).itemsStretch();
        defer pair.end();
        resetsCard(c, app, st, every, now);
        if (by_model) |m| topModels(c, m);
    }

    widgets.section(c, "Providers");
    providerTable(c, app, st, every, now, narrow);
    const note = ui.div(c).wFull().px(4).pt(10);
    defer note.end();
    ui.text(c, "Tokens are as providers reported them; ~ marks Clover's estimate where one sent none. A limit says where its figure is from: reported by the provider, your plan, or listed by public sources (then \"used\" is what Clover sent).", .{ .size = 11.5, .color = theme.extraOf(c).faint, .wrap = true, .line_height = 17 });
}

/// A line of explanation, then the period at the right.
pub fn toolbar(c: *ui.Context, st: *State, text: []const u8) void {
    const row = ui.div(c).row().wFull().gap(12).itemsCenter().pb(4);
    defer row.end();
    {
        const words = ui.div(c).column().grow().minW(0);
        defer words.end();
        ui.text(c, text, .{ .size = 13, .color = c.theme.muted, .wrap = true });
    }
    _ = kit.select(c, "usage-range", &range_names, &st.range, .{ .width = 140 });
}

/// Four figures across (two by two on a narrow window), each against the
/// period before.
fn headline(c: *ui.Context, s: data.Summary, days: usize, narrow: bool, app: *App) void {
    var used: usize = 0;
    for (s.series) |x| if (!std.mem.eql(u8, x.name, "Other")) {
        used += 1;
    };
    const vs = c.print("vs previous {d} days", .{days});
    const rate = if (s.total.requests > 0) @as(f64, @floatFromInt(s.total.errors)) * 100 / @as(f64, @floatFromInt(s.total.requests)) else 0;
    const cells = [_]Stat{
        .{ .label = "Requests", .value = widgets.short(c, s.total.requests), .now = s.total.requests, .before = s.before.requests, .note = vs },
        .{ .label = "Tokens", .value = widgets.short(c, s.total.tokens), .now = s.total.tokens, .before = s.before.tokens, .note = if (s.total.estimated > 0) c.print("+ ~{s} estimated", .{widgets.short(c, s.total.estimated)}) else vs },
        .{ .label = "Failed", .value = widgets.short(c, s.total.errors), .note = c.print("{d:.1}% of requests", .{rate}), .bad = s.total.errors > 0 },
        .{ .label = "Providers", .value = c.print("{d}", .{used}), .note = c.print("used, of {d} connected", .{app.connectedCount()}) },
    };
    statGrid(c, &cells, narrow);
}

pub const Stat = struct {
    label: []const u8,
    value: []const u8,
    note: []const u8 = "",
    /// For the change against the period before; equal means none shown.
    now: u64 = 0,
    before: u64 = 0,
    bad: bool = false,
};

pub fn statGrid(c: *ui.Context, cells: []const Stat, narrow: bool) void {
    const per_row: usize = if (narrow) 2 else cells.len;
    const grid = ui.div(c).column().wFull().gap(10);
    defer grid.end();
    var i: usize = 0;
    while (i < cells.len) : (i += per_row) {
        ui.keyInt(c, i);
        const row = ui.div(c).row().wFull().gap(10);
        defer row.end();
        for (cells[i..@min(cells.len, i + per_row)]) |cell| stat(c, cell);
    }
}

fn stat(c: *ui.Context, s: Stat) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    ui.key(c, s.label);
    // Equal shares of the row: no width of its own, the column inside
    // takes what the row gives.
    const outer = ui.div(c).row().w(0).grow().minW(0).rounded(12).border(th.border).bg(th.surface);
    defer outer.end();
    const d = ui.div(c).column().grow().minW(0).px(14).py(12).gap(4);
    defer d.end();
    ui.text(c, s.label, .{ .size = 12, .color = th.muted });
    {
        const line = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer line.end();
        ui.text(c, s.value, .{ .size = 24, .family = theme.mono, .weight = .medium, .tabular = true, .color = if (s.bad) th.danger else th.text });
        var buf: [24]u8 = undefined;
        if (data.change(&buf, s.now, s.before)) |pct| {
            const chip = ui.div(c).px(6).py(2).rounded(6).bg(x.row_active);
            defer chip.end();
            ui.text(c, c.print("{s}", .{pct}), .{ .size = 11, .family = theme.mono, .color = th.muted });
        }
    }
    ui.text(c, s.note, .{ .size = 11, .color = x.faint, .truncate = .ellipsis });
}

/// One limit's reset, as a person says it: "in 2 h 10 min", "rolling".
pub fn resetText(c: *ui.Context, r: limits.Reset, now: i64) []const u8 {
    return switch (r) {
        .at => |t| countdown(c, t - now),
        .rolling => |w| c.print("counts {s}", .{w}),
        .unknown => "reset not given",
    };
}

const Upcoming = struct { name: []const u8, what: []const u8, at: i64, id: []const u8 };

/// What comes round next across every provider: windows with a moment
/// to reset, and providers resting after errors.
fn resetsCard(c: *ui.Context, app: *App, st: *State, every: ?data.Summary, now: i64) void {
    const th = c.theme;
    var list: std.ArrayList(Upcoming) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    for (app.cfg.value.providers) |p| seen.append(c.alloc(), p.id) catch {};
    if (every) |s| for (s.series) |x| for (seen.items) |id| {
        if (std.mem.eql(u8, id, x.name)) break;
    } else seen.append(c.alloc(), x.name) catch {};
    for (seen.items) |id| {
        const name = if (registry.find(app.cfg.value, id)) |p| p.name else id;
        const health = app.route.status(id);
        if (health.until > now) list.append(c.alloc(), .{ .name = name, .what = "Resting after errors", .at = health.until, .id = id }) catch {};
        for (limits.of(c, app, id, now)) |l| switch (l.reset) {
            // A listed daily count matters only once something was sent.
            .at => |t| if (l.source != .listed or l.share > 0) list.append(c.alloc(), .{ .name = name, .what = l.what, .at = t, .id = id }) catch {},
            else => {},
        };
    }
    std.mem.sort(Upcoming, list.items, {}, struct {
        fn lessThan(_: void, a: Upcoming, b: Upcoming) bool {
            return a.at < b.at;
        }
    }.lessThan);
    const card = widgets.card(c);
    defer card.end();
    _ = card.p(16).gap(10).w(0).grow().minW(0);
    ui.text(c, "Next resets", .{ .size = 13, .weight = .semibold });
    if (list.items.len == 0) {
        ui.text(c, "No provider has said when a limit resets. Figures arrive with answers.", .{ .size = 12, .color = th.muted, .wrap = true });
        return;
    }
    for (list.items[0..@min(5, list.items.len)]) |u| {
        ui.key(c, c.print("{s}\x00{s}", .{ u.id, u.what }));
        // A reset opens its provider's page.
        const row = ui.div(c).row().wFull().px(8).py(4).gap(10).itemsCenter().rounded(8).hover(theme.extraOf(c).row_hover).control();
        defer row.end();
        if (row.clicked()) {
            st.openProvider(u.id);
            c.changed = true;
        }
        {
            const words = ui.div(c).column().grow().minW(0);
            defer words.end();
            ui.text(c, u.name, .{ .size = 12.5, .truncate = .ellipsis });
            ui.text(c, u.what, .{ .size = 11, .color = th.muted, .truncate = .ellipsis });
        }
        ui.text(c, countdown(c, u.at - now), .{ .size = 12, .family = theme.mono, .tabular = true });
    }
}

/// The busiest models, as bars of one length.
fn topModels(c: *ui.Context, s: data.Summary) void {
    const th = c.theme;
    const card = widgets.card(c);
    defer card.end();
    _ = card.p(16).gap(10).w(0).grow().minW(0);
    ui.text(c, "Top models", .{ .size = 13, .weight = .semibold });
    if (s.series.len == 0) {
        ui.text(c, "No model has answered in this period.", .{ .size = 12, .color = th.muted });
        return;
    }
    const top = @max(1, s.series[0].sum.of(s.metric));
    for (s.series[0..@min(5, s.series.len)], 0..) |m, i| {
        ui.key(c, m.name);
        const col = ui.div(c).column().wFull().gap(4);
        defer col.end();
        {
            const line = ui.div(c).row().wFull().gap(8);
            defer line.end();
            {
                const name = ui.div(c).column().grow().minW(0);
                defer name.end();
                ui.text(c, m.name, .{ .size = 12, .family = theme.mono, .truncate = .middle });
            }
            ui.text(c, widgets.short(c, m.sum.of(s.metric)), .{ .size = 12, .family = theme.mono, .color = th.muted });
        }
        const share = @as(f32, @floatFromInt(m.sum.of(s.metric))) / @as(f32, @floatFromInt(top));
        const track = ui.div(c).row().wFull().h(4).rounded(2).bg(th.track);
        defer track.end();
        ui.div(c).h(4).w(@max(4, share * widthOf(c, track, 200))).rounded(2).bg(charts.color(c, i, m.name)).end();
    }
}

/// One row per provider: health, activity, its fullest limit and next
/// reset. A row opens the provider's page.
fn providerTable(c: *ui.Context, app: *App, st: *State, every: ?data.Summary, now: i64, narrow: bool) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    var ids: std.ArrayList([]const u8) = .empty;
    if (every) |s| for (s.series) |series| ids.append(c.alloc(), series.name) catch {};
    for (app.cfg.value.providers) |p| for (ids.items) |id| {
        if (std.mem.eql(u8, id, p.id)) break;
    } else ids.append(c.alloc(), p.id) catch {};
    const g = widgets.group(c);
    defer g.end();
    if (ids.items.len == 0) return widgets.empty(c, "chart.bar.xaxis", "Nothing yet", "Connect a provider, and its use shows here.");
    for (ids.items, 0..) |id, i| {
        // Keyed by provider, not place: the order follows use, and a row's
        // hover stays with its provider when it moves.
        ui.key(c, id);
        if (i > 0) widgets.rule(c);
        const series: ?data.Series = if (every) |s| for (s.series) |one| {
            if (std.mem.eql(u8, one.name, id)) break one;
        } else null else null;
        const known = limits.of(c, app, id, now);
        const health = app.route.status(id);
        const row = ui.div(c).row().wFull().h(56).px(14).gap(14).itemsCenter().hover(x.row_hover).control();
        defer row.end();
        const dot = if (health.blocked) th.danger else if (health.until > now) x.warning else if (series != null) th.success else x.faint;
        ui.div(c).size(8, 8).roundedFull().bg(dot).end();
        {
            const name = ui.div(c).column().grow().minW(0).gap(2);
            defer name.end();
            ui.text(c, if (registry.find(app.cfg.value, id)) |p| p.name else id, .{ .size = 13, .weight = .medium, .truncate = .ellipsis });
            const sum = if (series) |s| s.sum else data.Total{};
            ui.text(c, c.print("{s} requests · {s} tokens{s}", .{ widgets.short(c, sum.requests), widgets.short(c, sum.tokens), if (sum.estimated > 0) c.print(" · ~{s}", .{widgets.short(c, sum.estimated)}) else "" }), .{ .size = 11, .family = theme.mono, .color = th.muted, .truncate = .ellipsis });
        }
        if (!narrow) {
            if (series) |s| charts.sparkline(c, s.values, th.accent, 96, 26) else ui.div(c).w(96).h(1).end();
            const lim = ui.div(c).column().w(150).gap(4);
            defer lim.end();
            if (limits.fullest(known)) |l| {
                const line = ui.div(c).row().wFull().gap(6).itemsCenter();
                defer line.end();
                {
                    const track = ui.div(c).row().grow().h(4).rounded(2).bg(th.track);
                    defer track.end();
                    ui.div(c).h(4).w(@max(3, l.share * widthOf(c, track, 110))).rounded(2).bg(charts.levelColor(c, l.share)).end();
                }
                ui.text(c, c.print("{d:.0}%", .{100 * l.share}), .{ .size = 11, .family = theme.mono, .color = th.muted });
            }
            const next = limits.nextReset(known, now);
            ui.text(c, if (next) |t| c.print("resets {s}", .{countdown(c, t - now)}) else if (known.len > 0) "rolling windows" else "no limits known", .{ .size = 11, .color = x.faint, .truncate = .ellipsis });
        }
        ui.icon(c, "chevron.right", .{ .size = 11, .color = x.faint });
        c.addA11y(row.index, .button, id, "", false, true);
        if (row.clicked()) {
            st.openProvider(id);
            c.changed = true;
        }
    }
}

/// "in 2 h 10 min", and a frame asked for when that text next changes.
pub fn countdown(c: *ui.Context, seconds: i64) []const u8 {
    c.frameIn(data.nextChange(seconds));
    var buf: [32]u8 = undefined;
    return c.print("in {s}", .{data.countdown(&buf, seconds)});
}

/// A box's width at the last layout, for a bar drawn inside it.
pub fn widthOf(c: *ui.Context, d: ui.Div, fallback: f32) f32 {
    return if (c.rects.get(d.id())) |r| r.w else fallback;
}
