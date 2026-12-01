//! Every provider Clover knows (built in, local, the user's own), which are
//! connected, and the models rotation may use for each.
const std = @import("std");
const catalog = @import("../catalog/catalog.zig");
const config = @import("config.zig");
const files = @import("files.zig");
const util = @import("util.zig");
const router = @import("router.zig");

pub const Provider = catalog.Provider;
pub const Found = @import("../providers/openai.zig").Found;

pub fn count(cfg: config.Config) usize {
    return catalog.local_providers.len + cfg.custom.len + catalog.cli_providers.len + catalog.builtin_providers.len;
}

/// Providers by index: the user's own first, then installed agents, the
/// catalog, then local servers.
pub fn at(cfg: config.Config, i: usize) Provider {
    if (i < cfg.custom.len) {
        const c = cfg.custom[i];
        return .{ .id = c.id, .name = c.name, .base_url = c.base_url, .keyless = c.keyless, .tier = .unknown, .sources = 0, .limits = "Your own endpoint." };
    }
    var n = i - cfg.custom.len;
    if (n < catalog.cli_providers.len) return catalog.cli_providers[n];
    n -= catalog.cli_providers.len;
    if (n < catalog.builtin_providers.len) return catalog.builtin_providers[n];
    n -= catalog.builtin_providers.len;
    return catalog.local_providers[n];
}

pub fn find(cfg: config.Config, id: []const u8) ?Provider {
    for (0..count(cfg)) |i| {
        const p = at(cfg, i);
        if (std.mem.eql(u8, p.id, id)) return p;
    }
    return null;
}

pub fn secretAccount(buf: []u8, id: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "provider:{s}", .{id}) catch id;
}

/// Whether a model id looks like it chats (not embeddings, speech or images).
pub fn chats(id: []const u8) bool {
    for ([_][]const u8{ "embed", "whisper", "tts", "rerank", "guard", "moderation", "transcri", "image", "-ocr", "bge-", "stable-diffusion", "flux", "lyria", "veo-", "orpheus", "speech", "voxtral" }) |w|
        if (std.ascii.findIgnoreCase(id, w) != null) return false;
    return true;
}

const cache_limit = 1024 * 1024;

fn cachePath(buf: []u8, id: []const u8) ![]const u8 {
    if (!util.isSafeName(id)) return error.BadId;
    return std.fmt.bufPrint(buf, "models/{s}.json", .{id});
}

/// A provider's list is asked for again after this long.
pub const stale_s = 24 * 3600;

const Saved = struct { fetched: i64 = 0, models: []const Found = &.{} };

fn saved(arena: std.mem.Allocator, root: files.Root, id: []const u8) Saved {
    var buf: [128]u8 = undefined;
    const bytes = (root.read(arena, cachePath(&buf, id) catch return .{}, cache_limit) catch return .{}) orelse return .{};
    return util.fromJson(Saved, arena, bytes) catch .{};
}

/// Models a provider listed when last asked.
pub fn discovered(arena: std.mem.Allocator, root: files.Root, id: []const u8) []const Found {
    return saved(arena, root, id).models;
}

/// Whether the provider has not been asked lately.
pub fn stale(arena: std.mem.Allocator, root: files.Root, id: []const u8, now: i64) bool {
    return saved(arena, root, id).fetched <= now - stale_s;
}

pub fn saveDiscovered(gpa: std.mem.Allocator, root: files.Root, id: []const u8, list: []const Found, now: i64) !void {
    var buf: [128]u8 = undefined;
    const bytes = try util.toJson(gpa, Saved{ .fetched = now, .models = list });
    defer gpa.free(bytes);
    if (bytes.len > cache_limit) return error.TooMany;
    try root.write(try cachePath(&buf, id), bytes);
}

/// A model as shown and chosen from: what the provider lists, with what the
/// catalog adds about it.
pub const Entry = struct {
    id: []const u8,
    context: u32 = 0,
    free: bool = false,
    /// The catalog says something of it.
    known: bool = false,
    paid: bool = false,
    quota: catalog.Limits = .{},
};

/// The provider's own list once asked for; until then, the catalog's names.
pub fn entries(arena: std.mem.Allocator, root: files.Root, p: Provider) ![]const Entry {
    const listed = discovered(arena, root, p.id);
    if (listed.len == 0) {
        const out = try arena.alloc(Entry, p.models.len);
        for (p.models, out) |m, *o| o.* = .{ .id = m.id, .free = m.free or marked(m.id), .known = true, .quota = m.quota };
        return out;
    }
    // Where some models cost nothing and others do not, the prices tell which
    // are free. Where all have a price, they say nothing of a free tier.
    const priced = for (listed) |m| {
        if (m.price == .free) break true;
    } else false;
    const out = try arena.alloc(Entry, listed.len);
    for (listed, out) |m, *o| {
        const hint: ?catalog.Model = for (p.models) |h| {
            if (std.mem.eql(u8, h.id, m.id)) break h;
        } else null;
        // A stated free-tier limit holds whatever the price beyond it.
        const covered = if (hint) |h| h.free and h.quota.any() else false;
        const sold = priced and m.price == .paid and !covered;
        o.* = .{
            .id = m.id,
            .context = m.context,
            .free = !sold and (m.price == .free or marked(m.id) or (if (hint) |h| h.free else false)),
            .known = hint != null,
            .paid = m.price == .paid,
            .quota = if (hint) |h| h.quota else .{},
        };
    }
    return out;
}

/// An id that says it is free.
fn marked(id: []const u8) bool {
    return std.mem.endsWith(u8, id, ":free") or std.mem.endsWith(u8, id, "/free") or std.mem.endsWith(u8, id, "-free");
}

pub fn models(arena: std.mem.Allocator, root: files.Root, p: Provider) ![]const []const u8 {
    const all = try entries(arena, root, p);
    const out = try arena.alloc([]const u8, all.len);
    for (all, out) |m, *o| o.* = m.id;
    return out;
}

const per_provider = 3;

/// Appends the models rotation may try on `p`: free ones, those the catalog
/// ranks first and in its order, then others by the room they have. With none
/// known to be free, one model, and only where the provider names no prices,
/// so nothing is bought unasked.
pub fn candidates(arena: std.mem.Allocator, root: files.Root, p: Provider, chosen: []const u8, out: *std.ArrayList(router.Candidate)) !void {
    if (chosen.len > 0) return out.append(arena, .{ .provider = p.id, .model = chosen });
    // An agent picks its own model unless told one.
    if (p.cli != .none) return out.append(arena, .{ .provider = p.id, .model = "default" });
    const all = try entries(arena, root, p);
    var ranked: std.ArrayList(Entry) = .empty;
    // The listed models the catalog names, in its order.
    for (p.models) |h| for (all) |m| {
        if (std.mem.eql(u8, h.id, m.id)) break try ranked.append(arena, m);
    };
    const known = ranked.items.len;
    for (all) |m| if (!m.known) try ranked.append(arena, m);
    std.mem.sort(Entry, ranked.items[known..], {}, roomier);

    var n: usize = 0;
    for (ranked.items) |m| {
        if (n == per_provider) return;
        if (!m.free or !chats(m.id)) continue;
        try out.append(arena, .{ .provider = p.id, .model = m.id });
        n += 1;
    }
    if (n > 0) return;
    for (all) |m| if (m.paid) return;
    for (ranked.items) |m| if (chats(m.id)) return out.append(arena, .{ .provider = p.id, .model = m.id });
}

fn roomier(_: void, a: Entry, b: Entry) bool {
    return a.context > b.context;
}

test "candidates are free chat models, by the live list" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root: files.Root = .{ .io = std.testing.io, .dir = tmp.dir, .path = "" };
    var out: std.ArrayList(router.Candidate) = .empty;
    const p: Provider = .{ .id = "p", .name = "P", .base_url = "https://x/v1", .models = &.{ .{ .id = "old", .free = true }, .{ .id = "kept", .free = true, .quota = .{ .rpm = 5 } } } };
    // Before the provider is asked, the catalog's names.
    try candidates(a, root, p, "", &out);
    try std.testing.expectEqual(2, out.items.len);

    // A model it no longer lists is gone, and a zero price makes one free.
    try saveDiscovered(std.testing.allocator, root, "p", &.{
        .{ .id = "kept", .price = .paid },
        .{ .id = "fresh", .price = .free, .context = 8000 },
        .{ .id = "x/whisper", .price = .free },
    }, 100);
    out.clearRetainingCapacity();
    try candidates(a, root, p, "", &out);
    // The one with a stated free limit stays free despite its price.
    try std.testing.expectEqual(2, out.items.len);
    try std.testing.expectEqualStrings("kept", out.items[0].model);
    try std.testing.expectEqualStrings("fresh", out.items[1].model);
    const e = try entries(a, root, p);
    try std.testing.expect(e[0].free and e[0].quota.rpm == 5);
    try std.testing.expectEqual(8000, e[1].context);

    // A price outweighs a bare "free" from the catalog.
    try saveDiscovered(std.testing.allocator, root, "p", &.{ .{ .id = "old", .price = .paid }, .{ .id = "fresh", .price = .free } }, 100);
    try std.testing.expect(!(try entries(a, root, p))[0].free);

    // Prices that are never zero say nothing of a free tier.
    try saveDiscovered(std.testing.allocator, root, "p", &.{ .{ .id = "other", .price = .paid }, .{ .id = "kept", .price = .paid } }, 100);
    out.clearRetainingCapacity();
    try candidates(a, root, p, "", &out);
    try std.testing.expectEqualStrings("kept", out.items[0].model);

    // With prices and nothing free, nothing is picked; without prices, one.
    try saveDiscovered(std.testing.allocator, root, "p", &.{.{ .id = "sold", .price = .paid }}, 100);
    out.clearRetainingCapacity();
    try candidates(a, root, p, "", &out);
    try std.testing.expectEqual(0, out.items.len);
    try saveDiscovered(std.testing.allocator, root, "p", &.{ .{ .id = "a" }, .{ .id = "b" } }, 100);
    try candidates(a, root, p, "", &out);
    try std.testing.expectEqual(1, out.items.len);
    try std.testing.expect(!stale(a, root, "p", 100 + stale_s - 1));
    try std.testing.expect(stale(a, root, "p", 100 + stale_s));
}
