//! Which provider answers next. Failures cool a provider (or one of its
//! models) down for a while; a refused key blocks it until the key changes.
const std = @import("std");
const usage = @import("usage.zig");

pub const Failure = union(enum) {
    /// The key was refused.
    auth,
    /// Credits or quota used up.
    exhausted,
    /// Asked to slow down, for this many seconds if it said.
    rate_limited: ?i64,
    /// A gateway's upstream limited this one model; its others may answer.
    upstream_limited: ?i64,
    /// This model is gone or not allowed.
    model,
    /// Network or server trouble.
    transient,
    /// The request itself was refused (too long, unsupported): not the
    /// provider's health.
    request,
};

pub fn classify(status: u16, retry_after: ?i64, message: []const u8) Failure {
    return switch (status) {
        401, 403 => .auth,
        402 => .exhausted,
        // How OpenRouter and gateways built on it pass on an upstream's refusal.
        429 => if (std.ascii.findIgnoreCase(message, "provider returned error") != null)
            .{ .upstream_limited = retry_after }
        else
            .{ .rate_limited = retry_after },
        404, 410 => .model,
        400, 413, 422 => if (std.ascii.findIgnoreCase(message, "api key") != null or std.ascii.findIgnoreCase(message, "api_key") != null)
            .auth
        else if (std.ascii.findIgnoreCase(message, "model not found") != null or std.ascii.findIgnoreCase(message, "does not exist") != null or std.ascii.findIgnoreCase(message, "decommissioned") != null)
            .model
        else
            .request,
        else => .transient,
    };
}

pub const Health = struct {
    /// Epoch seconds before which it is skipped.
    until: i64 = 0,
    strikes: u5 = 0,
    blocked: bool = false,
    /// The provider's words, shown on the dashboard.
    reason: [160]u8 = undefined,
    reason_len: u8 = 0,

    pub fn why(h: *const Health) []const u8 {
        return h.reason[0..h.reason_len];
    }
};

pub const Candidate = struct { provider: []const u8, model: []const u8 };

pub const Router = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Keyed by provider id, and by "provider\x00model" for a model.
    health: std.StringHashMapUnmanaged(Health) = .empty,
    turn: usize = 0,
    mutex: std.Io.Mutex = .init,

    pub fn deinit(r: *Router) void {
        var it = r.health.keyIterator();
        while (it.next()) |k| r.gpa.free(k.*);
        r.health.deinit(r.gpa);
    }

    fn slot(r: *Router, key: []const u8) !*Health {
        const entry = try r.health.getOrPut(r.gpa, key);
        if (!entry.found_existing) {
            entry.key_ptr.* = r.gpa.dupe(u8, key) catch |e| {
                _ = r.health.remove(key);
                return e;
            };
            entry.value_ptr.* = .{};
        }
        return entry.value_ptr;
    }

    fn modelKey(buf: []u8, provider: []const u8, model: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}\x00{s}", .{ provider, model }) catch provider;
    }

    pub fn failed(r: *Router, c: Candidate, f: Failure, message: []const u8, now: i64) !void {
        if (f == .request) return;
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        var buf: [320]u8 = undefined;
        const h = try r.slot(if (f == .model or f == .upstream_limited) modelKey(&buf, c.provider, c.model) else c.provider);
        const strikes = h.strikes;
        h.strikes +|= 1;
        const backoff = @as(i64, 1) << @min(strikes, 7);
        switch (f) {
            .auth => h.blocked = true,
            .exhausted => h.until = now + 6 * 3600,
            .rate_limited, .upstream_limited => |after| h.until = now + std.math.clamp(after orelse 30 * backoff, 1, 6 * 3600),
            .model => h.until = now + 3600,
            .transient => h.until = now + @min(10 * backoff, 600),
            .request => unreachable,
        }
        const clipped = @import("util.zig").clip(message, h.reason.len);
        @memcpy(h.reason[0..clipped.len], clipped);
        h.reason_len = @intCast(clipped.len);
    }

    pub fn succeeded(r: *Router, c: Candidate) void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        if (r.health.getPtr(c.provider)) |h| h.* = .{};
        var buf: [320]u8 = undefined;
        if (r.health.getPtr(modelKey(&buf, c.provider, c.model))) |h| h.* = .{};
    }

    /// Forgets a provider's trouble (its key or settings changed, or "retry now").
    pub fn reset(r: *Router, provider: []const u8) void {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        var it = r.health.iterator();
        while (it.next()) |e| {
            const k = e.key_ptr.*;
            if (std.mem.startsWith(u8, k, provider) and (k.len == provider.len or k[provider.len] == 0)) e.value_ptr.* = .{};
        }
    }

    pub fn status(r: *Router, provider: []const u8) Health {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        return if (r.health.get(provider)) |h| h else .{};
    }

    fn available(r: *Router, c: Candidate, quota: ?usage.Quota, now: i64) bool {
        var buf: [320]u8 = undefined;
        for ([_][]const u8{ c.provider, modelKey(&buf, c.provider, c.model) }) |k|
            if (r.health.get(k)) |h| if (h.blocked or h.until > now) return false;
        // A provider that said nothing is left is not asked before it resets.
        if (quota) |q| {
            if (q.requests_left == 0 and q.requests_reset > now) return false;
            if (q.tokens_left == 0 and q.tokens_reset > now) return false;
            if (q.plan.session_used >= 100 and q.plan.session_reset > now) return false;
            if (q.plan.week_used >= 100 and q.plan.week_reset > now) return false;
        }
        return true;
    }

    /// The candidates to try, best first, out of `all` (in the user's order).
    /// Round robin starts one further along each time. Empty when every one
    /// is cooling down or blocked.
    pub fn order(r: *Router, arena: std.mem.Allocator, all: []const Candidate, quotas: []const ?usage.Quota, round_robin: bool, now: i64) ![]Candidate {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        var out: std.ArrayList(Candidate) = .empty;
        for (all, 0..) |c, i| if (r.available(c, quotas[i], now)) try out.append(arena, c);
        if (round_robin and out.items.len > 1) {
            std.mem.rotate(Candidate, out.items, r.turn % out.items.len);
            r.turn +%= 1;
        }
        return out.items;
    }

    /// Seconds until the soonest of `all` may be tried again; null if all
    /// are blocked for their keys.
    pub fn soonest(r: *Router, all: []const Candidate, quotas: []const ?usage.Quota, now: i64) ?i64 {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        var best: ?i64 = null;
        for (all, 0..) |c, i| {
            var wait: i64 = 0;
            var buf: [320]u8 = undefined;
            var blocked = false;
            for ([_][]const u8{ c.provider, modelKey(&buf, c.provider, c.model) }) |k| if (r.health.get(k)) |h| {
                blocked = blocked or h.blocked;
                wait = @max(wait, h.until - now);
            };
            if (blocked) continue;
            if (quotas[i]) |q| {
                if (q.requests_left == 0) wait = @max(wait, q.requests_reset - now);
                if (q.tokens_left == 0) wait = @max(wait, q.tokens_reset - now);
                if (q.plan.session_used >= 100) wait = @max(wait, q.plan.session_reset - now);
                if (q.plan.week_used >= 100) wait = @max(wait, q.plan.week_reset - now);
            }
            best = if (best) |b| @min(b, wait) else wait;
        }
        return best;
    }
};

test "failures cool down, keys block, quota is respected, round robin turns" {
    const gpa = std.testing.allocator;
    var r: Router = .{ .gpa = gpa, .io = std.testing.io };
    defer r.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = [_]Candidate{ .{ .provider = "a", .model = "1" }, .{ .provider = "b", .model = "2" }, .{ .provider = "c", .model = "3" } };
    var quotas: [3]?usage.Quota = @splat(null);
    try r.failed(all[0], classify(429, 20, ""), "slow down", 1000);
    try r.failed(all[1], classify(401, null, ""), "bad key", 1000);
    var got = try r.order(a, &all, &quotas, false, 1000);
    try std.testing.expectEqual(1, got.len);
    try std.testing.expectEqualStrings("c", got[0].provider);
    quotas[2] = .{ .provider = "c", .requests_left = 0, .requests_reset = 1005 };
    got = try r.order(a, &all, &quotas, false, 1000);
    try std.testing.expectEqual(0, got.len);
    try std.testing.expectEqual(5, r.soonest(&all, &quotas, 1000).?);
    got = try r.order(a, &all, &quotas, false, 1021);
    try std.testing.expectEqual(2, got.len);
    r.reset("b");
    quotas[2] = null;
    const first = try r.order(a, &all, &quotas, true, 2000);
    const second = try r.order(a, &all, &quotas, true, 2000);
    try std.testing.expect(!std.mem.eql(u8, first[0].provider, second[0].provider));
    // A missing model rests alone.
    try r.failed(all[2], classify(404, null, ""), "gone", 3000);
    try std.testing.expectEqual(0, r.status("c").until);
    r.succeeded(all[2]);
    try std.testing.expectEqual(3, (try r.order(a, &all, &quotas, false, 3000)).len);
    try std.testing.expect(classify(400, null, "Invalid API Key") == .auth);
    try std.testing.expect(classify(400, null, "context too long") == .request);
    // One model limited upstream leaves the gateway's other models usable.
    const gateway = [_]Candidate{ .{ .provider = "g", .model = "x" }, .{ .provider = "g", .model = "y" } };
    try r.failed(gateway[0], classify(429, null, "Provider returned error"), "busy", 4000);
    got = try r.order(a, &gateway, quotas[0..2], false, 4000);
    try std.testing.expectEqual(1, got.len);
    try std.testing.expectEqualStrings("y", got[0].model);
}
