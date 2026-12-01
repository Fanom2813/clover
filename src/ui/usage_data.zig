//! What the Usage screens draw, gathered from the ledger's rows in one
//! pass: totals for a period and the one before it, and a value per day
//! for each provider or model. No drawing here, so it is tested alone.
const std = @import("std");
const usage = @import("../core/usage.zig");

pub const Metric = enum { requests, tokens };
pub const By = enum { provider, model };

pub const Total = struct {
    requests: u64 = 0,
    errors: u64 = 0,
    /// Reported by providers.
    tokens: u64 = 0,
    /// Clover's guess where a provider reported none.
    estimated: u64 = 0,

    pub fn add(t: *Total, r: usage.Row) void {
        t.requests += r.requests;
        t.errors += r.errors;
        t.tokens += r.tokens_in + r.tokens_out;
        t.estimated += r.est_in + r.est_out;
    }

    /// What a chart counts: tokens include the estimates, and say so.
    pub fn of(t: Total, m: Metric) u64 {
        return switch (m) {
            .requests => t.requests,
            .tokens => t.tokens + t.estimated,
        };
    }
};

/// One provider or model: its totals, and its value for each day.
pub const Series = struct {
    name: []const u8,
    sum: Total = .{},
    values: []u64,

    fn total(s: Series, m: Metric) u64 {
        return s.sum.of(m);
    }
};

pub const Summary = struct {
    /// The day of `values[0]` (days since 1970, UTC).
    first: i32,
    days: usize,
    metric: Metric,
    total: Total = .{},
    /// The same number of days just before.
    before: Total = .{},
    /// Biggest first. Past `top`, the rest are added into one "Other".
    series: []Series,
    /// Each day's sum over all series.
    daily: []u64,

    pub fn peak(s: Summary) u64 {
        var top: u64 = 0;
        for (s.daily) |v| top = @max(top, v);
        return top;
    }
};

/// Rows of the last `days` up to `today`, of provider `only` (or all),
/// grouped by provider or model. `top` = 0 keeps every series.
pub fn summarize(a: std.mem.Allocator, rows: []const usage.Row, today: i32, days: usize, metric: Metric, only: ?[]const u8, by: By, top: usize) !Summary {
    const first = today - @as(i32, @intCast(days)) + 1;
    var all: std.ArrayList(Series) = .empty;
    var s: Summary = .{ .first = first, .days = days, .metric = metric, .series = &.{}, .daily = try a.alloc(u64, days) };
    @memset(s.daily, 0);
    for (rows) |r| {
        if (only) |id| if (!std.mem.eql(u8, r.provider, id)) continue;
        if (r.day > today) continue;
        if (r.day < first) {
            if (r.day >= first - @as(i32, @intCast(days))) s.before.add(r);
            continue;
        }
        s.total.add(r);
        const name = if (by == .provider) r.provider else r.model;
        const series = for (all.items) |*x| {
            if (std.mem.eql(u8, x.name, name)) break x;
        } else blk: {
            const values = try a.alloc(u64, days);
            @memset(values, 0);
            try all.append(a, .{ .name = name, .values = values });
            break :blk &all.items[all.items.len - 1];
        };
        series.sum.add(r);
        var one: Total = .{};
        one.add(r);
        const i: usize = @intCast(r.day - first);
        series.values[i] += one.of(metric);
        s.daily[i] += one.of(metric);
    }
    const Order = struct {
        m: Metric,
        fn lessThan(o: @This(), x: Series, y: Series) bool {
            const a_ = x.total(o.m);
            const b_ = y.total(o.m);
            return if (a_ != b_) a_ > b_ else std.mem.lessThan(u8, x.name, y.name);
        }
    };
    std.mem.sort(Series, all.items, Order{ .m = metric }, Order.lessThan);
    if (top > 0 and all.items.len > top + 1) {
        var other: Series = .{ .name = "Other", .values = try a.alloc(u64, days) };
        @memset(other.values, 0);
        for (all.items[top..]) |x| {
            other.sum.requests += x.sum.requests;
            other.sum.errors += x.sum.errors;
            other.sum.tokens += x.sum.tokens;
            other.sum.estimated += x.sum.estimated;
            for (other.values, x.values) |*o, v| o.* += v;
        }
        all.items[top] = other;
        all.items.len = top + 1;
    }
    s.series = all.items;
    return s;
}

/// "+12%" against the period before; null when there is nothing to compare.
pub fn change(buf: []u8, now: u64, before: u64) ?[]const u8 {
    if (before == 0) return null;
    const pct = (@as(f64, @floatFromInt(now)) - @as(f64, @floatFromInt(before))) * 100 / @as(f64, @floatFromInt(before));
    return std.fmt.bufPrint(buf, "{s}{d:.0}%", .{ if (pct >= 0) "+" else "", pct }) catch null;
}

/// "42 s", "5 min", "2 h 10 min", "3 d 4 h": how long until a reset.
pub fn countdown(buf: []u8, seconds: i64) []const u8 {
    const s = @max(0, seconds);
    const r = if (s < 60)
        std.fmt.bufPrint(buf, "{d} s", .{s})
    else if (s < 3600)
        std.fmt.bufPrint(buf, "{d} min", .{@divTrunc(s, 60)})
    else if (s < 86400) blk: {
        const m = @divTrunc(@mod(s, 3600), 60);
        break :blk if (m == 0) std.fmt.bufPrint(buf, "{d} h", .{@divTrunc(s, 3600)}) else std.fmt.bufPrint(buf, "{d} h {d} min", .{ @divTrunc(s, 3600), m });
    } else blk: {
        const h = @divTrunc(@mod(s, 86400), 3600);
        break :blk if (h == 0) std.fmt.bufPrint(buf, "{d} d", .{@divTrunc(s, 86400)}) else std.fmt.bufPrint(buf, "{d} d {d} h", .{ @divTrunc(s, 86400), h });
    };
    return r catch "";
}

/// Seconds until `countdown(seconds)` reads differently: each second under a
/// minute, then at the minute (or the hour, past a day). A screen asks for
/// a frame then, not every second.
pub fn nextChange(seconds: i64) f32 {
    const s = @max(0, seconds);
    const step: i64 = if (s < 60) 1 else if (s < 86400) 60 else 3600;
    const left = @mod(s, step);
    return @floatFromInt(if (left == 0) step else left);
}

const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// "Nov 18" for a day since 1970 (UTC).
pub fn dayName(buf: []u8, day: i32) []const u8 {
    const ed: std.time.epoch.EpochDay = .{ .day = @intCast(@max(0, day)) };
    const md = ed.calculateYearDay().calculateMonthDay();
    return std.fmt.bufPrint(buf, "{s} {d}", .{ months[md.month.numeric() - 1], md.day_index + 1 }) catch "";
}

/// A round number at or above `n` for a chart's top line: 1, 2 or 5 × 10^k.
pub fn niceCeiling(n: u64) u64 {
    if (n <= 1) return 1;
    var step: u64 = 1;
    while (true) : (step *= 10) {
        for ([_]u64{ 1, 2, 5 }) |k| if (k * step >= n) return k * step;
    }
}

test "summarize groups, orders and folds the rest into Other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = [_]usage.Row{
        .{ .day = 100, .provider = "groq", .model = "a", .requests = 5, .tokens_in = 10 },
        .{ .day = 99, .provider = "groq", .model = "b", .requests = 1, .errors = 1, .est_in = 4 },
        .{ .day = 100, .provider = "mistral", .model = "c", .requests = 3 },
        .{ .day = 98, .provider = "cerebras", .model = "d", .requests = 2 },
        .{ .day = 97, .provider = "groq", .model = "a", .requests = 7 }, // the period before
        .{ .day = 90, .provider = "groq", .model = "a", .requests = 9 }, // older still
    };
    const s = try summarize(a, &rows, 100, 3, .requests, null, .provider, 1);
    try std.testing.expectEqual(11, s.total.requests);
    try std.testing.expectEqual(7, s.before.requests);
    try std.testing.expectEqual(2, s.series.len);
    try std.testing.expectEqualStrings("groq", s.series[0].name);
    try std.testing.expectEqualStrings("Other", s.series[1].name);
    try std.testing.expectEqual(5, s.series[1].sum.requests);
    try std.testing.expectEqualSlices(u64, &.{ 2, 1, 8 }, s.daily);
    try std.testing.expectEqual(8, s.peak());
    // One provider, by model, counting tokens (estimates included).
    const t = try summarize(a, &rows, 100, 3, .tokens, "groq", .model, 0);
    try std.testing.expectEqual(2, t.series.len);
    try std.testing.expectEqualStrings("a", t.series[0].name);
    try std.testing.expectEqualSlices(u64, &.{ 0, 4, 10 }, t.daily);
}

test "figures read as people say them" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("42 s", countdown(&buf, 42));
    try std.testing.expectEqualStrings("5 min", countdown(&buf, 330));
    try std.testing.expectEqualStrings("2 h 10 min", countdown(&buf, 7800));
    try std.testing.expectEqualStrings("3 d", countdown(&buf, 3 * 86400 + 59));
    try std.testing.expectEqualStrings("+50%", change(&buf, 15, 10).?);
    try std.testing.expectEqualStrings("-20%", change(&buf, 8, 10).?);
    try std.testing.expect(change(&buf, 8, 0) == null);
    try std.testing.expectEqual(1, nextChange(42));
    try std.testing.expectEqual(30, nextChange(7830));
    try std.testing.expectEqual(60, nextChange(7800));
    try std.testing.expectEqualStrings("Jan 1", dayName(&buf, 0));
    try std.testing.expectEqualStrings("Dec 1", dayName(&buf, @intCast(@divFloor(1796083200, 86400))));
    try std.testing.expectEqual(50, niceCeiling(42));
    try std.testing.expectEqual(200, niceCeiling(101));
    try std.testing.expectEqual(1, niceCeiling(0));
}
