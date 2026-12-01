//! The provider database compiled into the app: static data, so it costs no
//! parsing at start and no heap. `data/providers.json` holds the full record.
const std = @import("std");

pub const Tier = enum { permanent, trial, promo, local, unknown };

/// A free tier's figures as sources state them: requests (r) and tokens (t)
/// per minute, hour, day and month. 0: not stated.
pub const Limits = struct {
    rpm: u32 = 0,
    rph: u32 = 0,
    rpd: u32 = 0,
    rpmo: u32 = 0,
    tpm: u32 = 0,
    tph: u32 = 0,
    tpd: u32 = 0,
    tpmo: u32 = 0,
    /// Counted across all the provider's models, not for each.
    shared: bool = false,

    pub fn any(l: Limits) bool {
        return l.rpm | l.rph | l.rpd | l.rpmo | l.tpm | l.tph | l.tpd | l.tpmo != 0;
    }
};

/// What a provider's own model list does not say about one of its models.
/// Which models exist, their context and price are asked for at run time.
pub const Model = struct {
    id: []const u8,
    /// A source lists it as costing nothing.
    free: bool = false,
    quota: Limits = .{},
};

/// A program installed on this computer that answers instead of a web API.
pub const Cli = enum { none, claude, codex, opencode, fx };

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
    /// Figures that hold for every model without its own.
    quota: Limits = .{},
    models: []const Model = &.{},
    cli: Cli = .none,
};

pub const builtin_providers: []const Provider = @import("providers.zon");

/// Servers that run on this computer.
pub const local_providers = [_]Provider{
    .{ .id = "ollama", .name = "Ollama (this computer)", .base_url = "http://localhost:11434/v1", .key_url = "https://ollama.com", .tier = .local, .keyless = true, .limits = "Runs locally. Use Discover to list installed models." },
    .{ .id = "lmstudio", .name = "LM Studio (this computer)", .base_url = "http://localhost:1234/v1", .key_url = "https://lmstudio.ai", .tier = .local, .keyless = true, .limits = "Runs locally. Use Discover to list loaded models." },
};

/// Command-line agents Clover can drive with the account they are signed in
/// to. Each is started for one answer and ends with it.
pub const cli_providers = [_]Provider{
    .{ .id = "cli-claude", .name = "Claude Code (installed)", .base_url = "", .cli = .claude, .tier = .local, .keyless = true, .key_url = "https://code.claude.com", .limits = "Uses your Claude Code sign-in and its plan limits.", .models = &.{ .{ .id = "default" }, .{ .id = "sonnet" }, .{ .id = "opus" }, .{ .id = "haiku" } } },
    .{ .id = "cli-codex", .name = "Codex (installed)", .base_url = "", .cli = .codex, .tier = .local, .keyless = true, .key_url = "https://developers.openai.com/codex", .limits = "Uses your Codex sign-in and its plan limits.", .models = &.{.{ .id = "default" }} },
    .{ .id = "cli-opencode", .name = "opencode (installed)", .base_url = "", .cli = .opencode, .tier = .local, .keyless = true, .key_url = "https://opencode.ai", .limits = "Uses the providers opencode is signed in to.", .models = &.{.{ .id = "default" }} },
    .{ .id = "cli-fx", .name = "fx (installed)", .base_url = "", .cli = .fx, .tier = .local, .keyless = true, .key_url = "https://fx.sh", .limits = "Uses the provider fx is set to. Not yet tried with a model that answered.", .models = &.{.{ .id = "default" }} },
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
