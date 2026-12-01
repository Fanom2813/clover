//! Every provider Clover knows (built in, local, the user's own), which are
//! connected, and the models rotation may use for each.
const std = @import("std");
const catalog = @import("../catalog/catalog.zig");
const config = @import("config.zig");
const files = @import("files.zig");
const util = @import("util.zig");
const router = @import("router.zig");

pub const Provider = catalog.Provider;

pub fn count(cfg: config.Config) usize {
    return catalog.local_providers.len + cfg.custom.len + catalog.builtin_providers.len;
}

/// Providers by index: the user's own first, then the catalog, then local.
pub fn at(cfg: config.Config, i: usize) Provider {
    if (i < cfg.custom.len) {
        const c = cfg.custom[i];
        return .{ .id = c.id, .name = c.name, .base_url = c.base_url, .keyless = c.keyless, .tier = .unknown, .sources = 0, .limits = "Your own endpoint." };
    }
    var n = i - cfg.custom.len;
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

/// On a marketplace that also sells models, only its free ones are used
/// without being asked for by name.
fn freeHere(provider: []const u8, model: []const u8) bool {
    if (std.mem.eql(u8, provider, "openrouter") or std.mem.eql(u8, provider, "kilo-code"))
        return std.mem.endsWith(u8, model, ":free") or std.mem.endsWith(u8, model, "/free");
    return true;
}

const cache_limit = 512 * 1024;

fn cachePath(buf: []u8, id: []const u8) ![]const u8 {
    if (!util.isSafeName(id)) return error.BadId;
    return std.fmt.bufPrint(buf, "models/{s}.json", .{id});
}

/// Models a provider listed when last asked.
pub fn discovered(arena: std.mem.Allocator, root: files.Root, id: []const u8) []const []const u8 {
    var buf: [128]u8 = undefined;
    const bytes = (root.read(arena, cachePath(&buf, id) catch return &.{}, cache_limit) catch return &.{}) orelse return &.{};
    return util.fromJson([]const []const u8, arena, bytes) catch &.{};
}

pub fn saveDiscovered(gpa: std.mem.Allocator, root: files.Root, id: []const u8, list: []const []const u8) !void {
    var buf: [128]u8 = undefined;
    const bytes = try util.toJson(gpa, list);
    defer gpa.free(bytes);
    if (bytes.len > cache_limit) return error.TooMany;
    try root.write(try cachePath(&buf, id), bytes);
}

/// All of a provider's models: what it listed, or else the catalog's.
pub fn models(arena: std.mem.Allocator, root: files.Root, p: Provider) ![]const []const u8 {
    const listed = discovered(arena, root, p.id);
    if (listed.len > 0) return listed;
    const out = try arena.alloc([]const u8, p.models.len);
    for (p.models, out) |m, *o| o.* = m.id;
    return out;
}

const per_provider = 3;

/// Appends the models rotation may try on `p`.
pub fn candidates(arena: std.mem.Allocator, root: files.Root, p: Provider, chosen: []const u8, out: *std.ArrayList(router.Candidate)) !void {
    if (chosen.len > 0) return out.append(arena, .{ .provider = p.id, .model = chosen });
    const listed = discovered(arena, root, p.id);
    var n: usize = 0;
    // The catalog's free models first, as long as the provider still lists them.
    for (p.models) |m| {
        if (n == per_provider) return;
        if (!chats(m.id) or !freeHere(p.id, m.id)) continue;
        if (listed.len > 0) for (listed) |l| {
            if (std.mem.eql(u8, l, m.id)) break;
        } else continue;
        try out.append(arena, .{ .provider = p.id, .model = m.id });
        n += 1;
    }
    for (listed) |m| {
        if (n > 0) return;
        if (!chats(m) or !freeHere(p.id, m)) continue;
        try out.append(arena, .{ .provider = p.id, .model = m });
        n += 1;
    }
}

test "candidates are free chat models" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root: files.Root = .{ .io = std.testing.io, .dir = tmp.dir, .path = "" };
    var out: std.ArrayList(router.Candidate) = .empty;
    const p: Provider = .{ .id = "openrouter", .name = "O", .base_url = "https://x/v1", .models = &.{ .{ .id = "paid/model" }, .{ .id = "a/b:free" }, .{ .id = "x/whisper:free" } } };
    try candidates(a, root, p, "", &out);
    try std.testing.expectEqual(1, out.items.len);
    try std.testing.expectEqualStrings("a/b:free", out.items[0].model);
    try saveDiscovered(std.testing.allocator, root, "openrouter", &.{ "new/m:free", "paid/model" });
    out.clearRetainingCapacity();
    try candidates(a, root, p, "", &out);
    try std.testing.expectEqualStrings("new/m:free", out.items[0].model);
}
