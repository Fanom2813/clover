//! What response headers say about rate limits. Only what a provider
//! actually sends is recorded.
const std = @import("std");
const usage = @import("../core/usage.zig");

pub const Seen = struct {
    now: i64,
    quota: usage.Quota,
    retry_after: ?i64 = null,
    any: bool = false,

    pub fn header(s: *Seen, name: []const u8, value: []const u8) void {
        var buf: [64]u8 = undefined;
        if (name.len > buf.len) return;
        const n = std.ascii.lowerString(&buf, name);
        if (std.mem.eql(u8, n, "retry-after")) {
            s.retry_after = seconds(value, s.now);
            return;
        }
        var rest = n;
        if (std.mem.startsWith(u8, rest, "x-")) rest = rest[2..];
        if (!std.mem.startsWith(u8, rest, "ratelimit-")) return;
        rest = rest["ratelimit-".len..];
        const kind: enum { limit, remaining, reset } = if (std.mem.startsWith(u8, rest, "limit"))
            .limit
        else if (std.mem.startsWith(u8, rest, "remaining"))
            .remaining
        else if (std.mem.startsWith(u8, rest, "reset"))
            .reset
        else
            return;
        const tokens = std.mem.indexOf(u8, rest, "tokens") != null;
        const q = &s.quota;
        if (kind == .reset) {
            const in = seconds(value, s.now) orelse return;
            (if (tokens) &q.tokens_reset else &q.requests_reset).* = s.now + in;
        } else {
            const v = std.fmt.parseInt(i64, std.mem.trim(u8, value, " "), 10) catch return;
            if (v < 0) return;
            const slot = if (kind == .limit) (if (tokens) &q.tokens_limit else &q.requests_limit) else (if (tokens) &q.tokens_left else &q.requests_left);
            // Several windows (minute, day): keep the tightest.
            if (slot.* < 0 or v < slot.*) slot.* = v;
        }
        s.any = true;
    }
};

/// A wait in seconds from "30", "2m59.5s", "120ms", or an epoch time in
/// seconds or milliseconds.
pub fn seconds(value: []const u8, now: i64) ?i64 {
    const v = std.mem.trim(u8, value, " ");
    if (v.len == 0) return null;
    if (std.fmt.parseFloat(f64, v)) |n| {
        if (!std.math.isFinite(n) or n < 0) return null;
        const rel = if (n > 1e12) n / 1000 - @as(f64, @floatFromInt(now)) else if (n > 1e9) n - @as(f64, @floatFromInt(now)) else n;
        return @intFromFloat(std.math.clamp(@ceil(rel), 0, 31 * 86400));
    } else |_| {}
    var total: f64 = 0;
    var i: usize = 0;
    while (i < v.len) {
        const start = i;
        while (i < v.len and (std.ascii.isDigit(v[i]) or v[i] == '.')) i += 1;
        const n = std.fmt.parseFloat(f64, v[start..i]) catch return null;
        const unit = i;
        while (i < v.len and std.ascii.isAlphabetic(v[i])) i += 1;
        const u = v[unit..i];
        const scale: f64 = if (std.mem.eql(u8, u, "ms")) 0.001 else if (std.mem.eql(u8, u, "s")) 1 else if (std.mem.eql(u8, u, "m")) 60 else if (std.mem.eql(u8, u, "h")) 3600 else if (std.mem.eql(u8, u, "d")) 86400 else return null;
        total += n * scale;
    }
    return @intFromFloat(std.math.clamp(@ceil(total), 0, 31 * 86400));
}

test "reset formats and headers" {
    try std.testing.expectEqual(30, seconds("30", 0).?);
    try std.testing.expectEqual(180, seconds("2m59.5s", 0).?);
    try std.testing.expectEqual(1, seconds("120ms", 0).?);
    try std.testing.expectEqual(10, seconds("1800000010", 1800000000).?);
    try std.testing.expectEqual(5, seconds("1800000005000", 1800000000).?);
    try std.testing.expect(seconds("Wed, 21 Oct", 0) == null);
    var s: Seen = .{ .now = 100, .quota = .{ .provider = "p" } };
    s.header("X-RateLimit-Remaining-Requests", "99");
    s.header("x-ratelimit-limit-tokens", "6000");
    s.header("x-ratelimit-remaining-tokens-minute", "50");
    s.header("x-ratelimit-reset-requests", "6s");
    s.header("Retry-After", "7");
    s.header("content-type", "x");
    try std.testing.expectEqual(99, s.quota.requests_left);
    try std.testing.expectEqual(6000, s.quota.tokens_limit);
    try std.testing.expectEqual(50, s.quota.tokens_left);
    try std.testing.expectEqual(106, s.quota.requests_reset);
    try std.testing.expectEqual(7, s.retry_after.?);
}
