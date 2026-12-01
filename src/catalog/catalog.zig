//! The provider database compiled into the app: static data, so it costs no
//! parsing at start and no heap. `data/providers.json` holds the full record.
const std = @import("std");

pub const Tier = enum { permanent, trial, promo, local, unknown };

pub const Model = struct {
    id: []const u8,
    /// Context window in tokens; 0 when no source states it.
    context: u32 = 0,
};

pub const Provider = struct {
    id: []const u8,
    name: []const u8,
    base_url: []const u8,
    key_url: []const u8 = "",
    tier: Tier = .unknown,
    keyless: bool = false,
    card: bool = false,
    /// The latest date a source says it checked this entry.
    verified: []const u8 = "",
    sources: u8 = 1,
    /// The free tier as a source words it.
    limits: []const u8 = "",
    models: []const Model = &.{},
};

pub const builtin_providers: []const Provider = @import("providers.zon");

/// Servers that run on this computer.
pub const local_providers = [_]Provider{
    .{ .id = "ollama", .name = "Ollama (this computer)", .base_url = "http://localhost:11434/v1", .key_url = "https://ollama.com", .tier = .local, .keyless = true, .limits = "Runs locally. Use Discover to list installed models." },
    .{ .id = "lmstudio", .name = "LM Studio (this computer)", .base_url = "http://localhost:1234/v1", .key_url = "https://lmstudio.ai", .tier = .local, .keyless = true, .limits = "Runs locally. Use Discover to list loaded models." },
};

pub fn tierName(t: Tier) []const u8 {
    return switch (t) {
        .permanent => "Free tier",
        .trial => "Trial credits",
        .promo => "Promotion",
        .local => "Local",
        .unknown => "Unclassified",
    };
}

test "catalog entries are unique and callable only over safe URLs" {
    const net = @import("../core/net.zig");
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(std.testing.allocator);
    for (builtin_providers) |p| {
        try std.testing.expect(!(try seen.getOrPut(std.testing.allocator, p.id)).found_existing);
        try net.checkUrl(p.base_url);
        for (local_providers) |l| try std.testing.expect(!std.mem.eql(u8, l.id, p.id));
    }
    try std.testing.expect(builtin_providers.len > 100);
}
