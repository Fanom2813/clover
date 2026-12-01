//! A provider's limits as the Usage screens show them, each with how much
//! is used and when it resets, and where the figure comes from: the
//! provider's own headers, an installed agent's plan, or a public list
//! (then the "used" part is what Clover itself sent).
const std = @import("std");
const ui = @import("nanoui").ui;
const widgets = @import("widgets.zig");
const registry = @import("../core/registry.zig");
const usage = @import("../core/usage.zig");
const App = @import("../app.zig").App;

pub const Source = enum { reported, plan, listed };

/// How a window comes round again.
pub const Reset = union(enum) {
    /// At this moment (epoch seconds).
    at: i64,
    /// A rolling window this long: there is no single moment.
    rolling: []const u8,
    unknown,
};

pub const Limit = struct {
    what: []const u8,
    /// "12 of 1k", "44% used".
    figure: []const u8,
    share: f32,
    reset: Reset,
    source: Source,
};

const Window = struct { field: []const u8, what: []const u8, reset: enum { minute, hour, day, month } };
const windows = [_]Window{
    .{ .field = "rpm", .what = "Requests a minute", .reset = .minute },
    .{ .field = "rph", .what = "Requests an hour", .reset = .hour },
    .{ .field = "rpd", .what = "Requests a day", .reset = .day },
    .{ .field = "rpmo", .what = "Requests a month", .reset = .month },
    .{ .field = "tpm", .what = "Tokens a minute", .reset = .minute },
    .{ .field = "tph", .what = "Tokens an hour", .reset = .hour },
    .{ .field = "tpd", .what = "Tokens a day", .reset = .day },
    .{ .field = "tpmo", .what = "Tokens a month", .reset = .month },
};

fn ratio(used: u64, limit: u64) f32 {
    if (limit == 0) return 0;
    return @floatCast(std.math.clamp(@as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(limit)), 0, 1));
}

/// Every limit known for provider `id`, the provider's own figures first.
pub fn of(c: *ui.Context, app: *App, id: []const u8, now: i64) []Limit {
    var out: std.ArrayList(Limit) = .empty;
    const a = c.alloc();
    if (app.ledger.quota(id)) |q| {
        const pairs = [_]struct { what: []const u8, left: i64, limit: i64, reset: i64 }{
            .{ .what = "Requests", .left = q.requests_left, .limit = q.requests_limit, .reset = q.requests_reset },
            .{ .what = "Tokens", .left = q.tokens_left, .limit = q.tokens_limit, .reset = q.tokens_reset },
        };
        for (pairs) |p| {
            if (p.left < 0) continue;
            // A window that has come round since says nothing now.
            if (p.reset > 0 and p.reset <= now) continue;
            const limit: u64 = @intCast(@max(p.limit, 0));
            const left: u64 = @intCast(p.left);
            const used = limit -| left;
            out.append(a, .{
                .what = p.what,
                .figure = if (limit > 0) c.print("{s} left of {s}", .{ widgets.short(c, left), widgets.short(c, limit) }) else c.print("{s} left", .{widgets.short(c, left)}),
                .share = ratio(used, limit),
                .reset = if (p.reset > now) .{ .at = p.reset } else .unknown,
                .source = .reported,
            }) catch {};
        }
        const plans = [_]struct { what: []const u8, used: i16, reset: i64 }{
            .{ .what = "Plan, short window", .used = q.plan.session_used, .reset = q.plan.session_reset },
            .{ .what = "Plan, long window", .used = q.plan.week_used, .reset = q.plan.week_reset },
        };
        for (plans) |p| {
            if (p.used < 0 or (p.reset > 0 and p.reset <= now)) continue;
            out.append(a, .{
                .what = p.what,
                .figure = c.print("{d}% used", .{p.used}),
                .share = @as(f32, @floatFromInt(@min(p.used, 100))) / 100,
                .reset = if (p.reset > now) .{ .at = p.reset } else .unknown,
                .source = .plan,
            }) catch {};
        }
    }
    const p = registry.find(app.cfg.value, id) orelse return out.items;
    // Listed figures: the provider's own, else the busiest model's.
    var limits = p.quota;
    var model: []const u8 = "";
    if (!limits.any()) {
        var best: u64 = 0;
        for (p.models) |m| {
            if (!m.quota.any()) continue;
            const used = app.ledger.counted(p.id, m.id, now).rpmo;
            if (model.len == 0 or used > best) {
                model = m.id;
                limits = m.quota;
                best = used;
            }
        }
    }
    if (!limits.any()) return out.items;
    const sent = app.ledger.counted(p.id, if (limits.shared) "" else model, now);
    inline for (windows) |w| {
        const limit: u64 = @field(limits, w.field);
        if (limit > 0) {
            const used: u64 = @field(sent, w.field);
            out.append(a, .{
                .what = if (model.len > 0) c.print("{s} · {s}", .{ w.what, model }) else w.what,
                .figure = c.print("{s} of {s}", .{ widgets.short(c, used), widgets.short(c, limit) }),
                .share = ratio(used, limit),
                .reset = switch (w.reset) {
                    .minute => .{ .rolling = "the last minute" },
                    .hour => .{ .rolling = "the last hour" },
                    // Clover counts by UTC day, as most free tiers do.
                    .day => .{ .at = (@divFloor(now, 86400) + 1) * 86400 },
                    .month => .{ .rolling = "the last 30 days" },
                },
                .source = .listed,
            }) catch {};
        }
    }
    return out.items;
}

/// The most used of `list`, for a one-line summary.
pub fn fullest(list: []const Limit) ?Limit {
    var top: ?Limit = null;
    for (list) |l| if (top == null or l.share > top.?.share) {
        top = l;
    };
    return top;
}

/// When `list` next comes round, if any of it says. A listed window
/// nothing has been sent in yet does not count: its reset changes nothing.
pub fn nextReset(list: []const Limit, now: i64) ?i64 {
    var soon: ?i64 = null;
    for (list) |l| if (l.source != .listed or l.share > 0) switch (l.reset) {
        .at => |t| if (t > now and (soon == null or t < soon.?)) {
            soon = t;
        },
        else => {},
    };
    return soon;
}

/// "Reported", "Your plan", "Listed".
pub fn sourceName(s: Source) []const u8 {
    return switch (s) {
        .reported => "Reported",
        .plan => "Your plan",
        .listed => "Listed",
    };
}
