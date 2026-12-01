//! Usage counted per day, provider and model, plus the quota a provider last
//! reported in its response headers. Token counts say whether the provider
//! reported them or Clover estimated them; the two are never added together.
const std = @import("std");
const files = @import("files.zig");
const util = @import("util.zig");

pub const Row = struct {
    /// Days since 1970-01-01, UTC.
    day: i32,
    provider: []const u8,
    model: []const u8,
    requests: u64 = 0,
    errors: u64 = 0,
    tokens_in: u64 = 0,
    tokens_out: u64 = 0,
    est_in: u64 = 0,
    est_out: u64 = 0,
};

/// How much of a subscription an installed agent says is used. -1: it did
/// not say. A "session" is a window of hours, a "week" one of days.
pub const Plan = struct {
    session_used: i16 = -1,
    session_reset: i64 = 0,
    week_used: i16 = -1,
    week_reset: i64 = 0,
};

/// One recent request, kept for the windows shorter than a day.
pub const Event = struct {
    at: i64,
    provider: []const u8,
    model: []const u8,
    tokens: u64 = 0,
};

/// What Clover itself sent, in the windows free tiers are stated in.
pub const Counted = struct {
    rpm: u64 = 0,
    rph: u64 = 0,
    rpd: u64 = 0,
    rpmo: u64 = 0,
    tpm: u64 = 0,
    tph: u64 = 0,
    tpd: u64 = 0,
    tpmo: u64 = 0,
};

/// What a provider said is left. -1: it did not say.
pub const Quota = struct {
    provider: []const u8,
    requests_limit: i64 = -1,
    requests_left: i64 = -1,
    /// Epoch seconds when the request window resets.
    requests_reset: i64 = 0,
    tokens_limit: i64 = -1,
    tokens_left: i64 = -1,
    tokens_reset: i64 = 0,
    /// A figure from the provider's account endpoint, as text.
    account: []const u8 = "",
    plan: Plan = .{},
    seen: i64 = 0,
};

const File = struct { rows: []Row = &.{}, quotas: []Quota = &.{}, recent: []Event = &.{} };

const keep_days = 90;
const recent_s = 3600;
const recent_max = 1000;

pub const Ledger = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    root: files.Root,
    rows: std.ArrayList(Row) = .empty,
    quotas: std.ArrayList(Quota) = .empty,
    /// The last hour's requests; their names are the rows' own.
    recent: std.ArrayList(Event) = .empty,
    mutex: std.Io.Mutex = .init,

    pub fn load(gpa: std.mem.Allocator, root: files.Root) !Ledger {
        var l: Ledger = .{ .gpa = gpa, .arena = .init(gpa), .root = root };
        errdefer l.deinit();
        const a = l.arena.allocator();
        if (try root.read(gpa, "usage.json", 8 << 20)) |bytes| {
            defer gpa.free(bytes);
            const today = dayOf(util.nowSec(root.io));
            if (util.fromJson(File, a, bytes)) |f| {
                for (f.rows) |r| if (r.day > today - keep_days) try l.rows.append(gpa, r);
                try l.quotas.appendSlice(gpa, f.quotas);
                const now = util.nowSec(root.io);
                for (f.recent) |e| if (e.at > now - recent_s) try l.recent.append(gpa, e);
            } else |_| try root.write("usage.json.broken", bytes);
        }
        return l;
    }

    pub fn deinit(l: *Ledger) void {
        l.rows.deinit(l.gpa);
        l.quotas.deinit(l.gpa);
        l.recent.deinit(l.gpa);
        l.arena.deinit();
    }

    pub const Sample = struct {
        provider: []const u8,
        model: []const u8,
        failed: bool = false,
        tokens_in: u64 = 0,
        tokens_out: u64 = 0,
        estimated: bool = false,
    };

    pub fn record(l: *Ledger, s: Sample) !void {
        l.mutex.lockUncancelable(l.root.io);
        defer l.mutex.unlock(l.root.io);
        const day = dayOf(util.nowSec(l.root.io));
        const row = for (l.rows.items) |*r| {
            if (r.day == day and std.mem.eql(u8, r.provider, s.provider) and std.mem.eql(u8, r.model, s.model)) break r;
        } else blk: {
            const a = l.arena.allocator();
            try l.rows.append(l.gpa, .{ .day = day, .provider = try a.dupe(u8, s.provider), .model = try a.dupe(u8, s.model) });
            break :blk &l.rows.items[l.rows.items.len - 1];
        };
        const now = util.nowSec(l.root.io);
        while (l.recent.items.len > 0 and (l.recent.items.len >= recent_max or l.recent.items[0].at <= now - recent_s)) _ = l.recent.orderedRemove(0);
        try l.recent.append(l.gpa, .{ .at = now, .provider = row.provider, .model = row.model, .tokens = s.tokens_in + s.tokens_out });
        row.requests += 1;
        if (s.failed) row.errors += 1;
        if (s.estimated) {
            row.est_in += s.tokens_in;
            row.est_out += s.tokens_out;
        } else {
            row.tokens_in += s.tokens_in;
            row.tokens_out += s.tokens_out;
        }
        try l.saveLocked();
    }

    /// What was sent to `provider` (to one `model`, or all with "").
    /// A day is the UTC day; a month is the last 30 of them.
    pub fn counted(l: *Ledger, provider: []const u8, model: []const u8, now: i64) Counted {
        l.mutex.lockUncancelable(l.root.io);
        defer l.mutex.unlock(l.root.io);
        var c: Counted = .{};
        const today = dayOf(now);
        for (l.rows.items) |r| {
            if (!std.mem.eql(u8, r.provider, provider) or (model.len > 0 and !std.mem.eql(u8, r.model, model))) continue;
            const tokens = r.tokens_in + r.tokens_out + r.est_in + r.est_out;
            if (r.day == today) {
                c.rpd += r.requests;
                c.tpd += tokens;
            }
            if (r.day > today - 30) {
                c.rpmo += r.requests;
                c.tpmo += tokens;
            }
        }
        for (l.recent.items) |e| {
            if (!std.mem.eql(u8, e.provider, provider) or (model.len > 0 and !std.mem.eql(u8, e.model, model))) continue;
            if (e.at > now - 3600) {
                c.rph += 1;
                c.tph += e.tokens;
            }
            if (e.at > now - 60) {
                c.rpm += 1;
                c.tpm += e.tokens;
            }
        }
        return c;
    }

    /// Keeps what an agent said of its plan.
    pub fn setPlan(l: *Ledger, provider: []const u8, plan: Plan) !void {
        var q = l.quota(provider) orelse Quota{ .provider = provider };
        q.plan = plan;
        q.seen = util.nowSec(l.root.io);
        try l.setQuota(q);
    }

    /// Replaces what is known of a provider's quota.
    pub fn setQuota(l: *Ledger, q: Quota) !void {
        l.mutex.lockUncancelable(l.root.io);
        defer l.mutex.unlock(l.root.io);
        const a = l.arena.allocator();
        var next = q;
        const slot = for (l.quotas.items) |*old| {
            if (std.mem.eql(u8, old.provider, q.provider)) break old;
        } else blk: {
            try l.quotas.append(l.gpa, .{ .provider = try a.dupe(u8, q.provider) });
            break :blk &l.quotas.items[l.quotas.items.len - 1];
        };
        next.provider = slot.provider;
        next.account = if (q.account.len == 0 or std.mem.eql(u8, q.account, slot.account)) slot.account else try a.dupe(u8, q.account);
        slot.* = next;
        try l.saveLocked();
    }

    pub fn quota(l: *Ledger, provider: []const u8) ?Quota {
        l.mutex.lockUncancelable(l.root.io);
        defer l.mutex.unlock(l.root.io);
        for (l.quotas.items) |q| if (std.mem.eql(u8, q.provider, provider)) return q;
        return null;
    }

    fn saveLocked(l: *Ledger) !void {
        const bytes = try util.toJson(l.gpa, File{ .rows = l.rows.items, .quotas = l.quotas.items, .recent = l.recent.items });
        defer l.gpa.free(bytes);
        try l.root.write("usage.json", bytes);
    }
};

pub fn dayOf(epoch_sec: i64) i32 {
    return @intCast(@divFloor(epoch_sec, 86400));
}

test "usage separates reported from estimated and persists" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root: files.Root = .{ .io = std.testing.io, .dir = tmp.dir, .path = "" };
    {
        var l = try Ledger.load(gpa, root);
        defer l.deinit();
        try l.record(.{ .provider = "groq", .model = "m", .tokens_in = 10, .tokens_out = 5 });
        try l.record(.{ .provider = "groq", .model = "m", .tokens_in = 7, .tokens_out = 3, .estimated = true });
        try l.setQuota(.{ .provider = "groq", .requests_left = 9, .account = "x" });
        try l.setQuota(.{ .provider = "groq", .requests_left = 8 });
    }
    var l = try Ledger.load(gpa, root);
    defer l.deinit();
    try std.testing.expectEqual(1, l.rows.items.len);
    try std.testing.expectEqual(2, l.rows.items[0].requests);
    try std.testing.expectEqual(10, l.rows.items[0].tokens_in);
    try std.testing.expectEqual(7, l.rows.items[0].est_in);
    try std.testing.expectEqual(8, l.quota("groq").?.requests_left);
    try std.testing.expectEqualStrings("x", l.quota("groq").?.account);
    // The windows count what Clover sent, and survive a restart.
    const c = l.counted("groq", "m", util.nowSec(std.testing.io));
    try std.testing.expectEqual(2, c.rpm);
    try std.testing.expectEqual(25, c.tpd);
    try std.testing.expectEqual(0, l.counted("groq", "other", util.nowSec(std.testing.io)).rpmo);
}
