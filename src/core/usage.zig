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
    seen: i64 = 0,
};

const File = struct { rows: []Row = &.{}, quotas: []Quota = &.{} };

const keep_days = 90;

pub const Ledger = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    root: files.Root,
    rows: std.ArrayList(Row) = .empty,
    quotas: std.ArrayList(Quota) = .empty,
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
            } else |_| try root.write("usage.json.broken", bytes);
        }
        return l;
    }

    pub fn deinit(l: *Ledger) void {
        l.rows.deinit(l.gpa);
        l.quotas.deinit(l.gpa);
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
        const bytes = try util.toJson(l.gpa, File{ .rows = l.rows.items, .quotas = l.quotas.items });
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
}
