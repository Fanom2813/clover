//! Settings: which providers are on, MCP servers, agents, preferences.
//! No secret is ever a field here; secrets are looked up by account name.
const std = @import("std");
const files = @import("files.zig");
const util = @import("util.zig");

pub const ProviderSetting = struct {
    id: []const u8,
    enabled: bool = true,
    /// The model rotation uses for this provider; empty picks the catalog's first.
    model: []const u8 = "",
};

pub const CustomProvider = struct {
    id: []const u8,
    name: []const u8,
    base_url: []const u8,
    keyless: bool = false,
};

pub const McpKind = enum { stdio, http };

pub const McpServer = struct {
    name: []const u8,
    kind: McpKind = .stdio,
    /// stdio: the program and its arguments.
    command: []const []const u8 = &.{},
    /// http: the endpoint.
    url: []const u8 = "",
    /// Names of environment variables whose values are in the secret store.
    env: []const []const u8 = &.{},
    enabled: bool = true,
};

pub const Agent = struct {
    name: []const u8,
    prompt: []const u8 = "",
    /// Pin to a provider and model; empty rotates.
    provider: []const u8 = "",
    model: []const u8 = "",
    use_tools: bool = true,
    /// Skills always loaded for this agent.
    skills: []const []const u8 = &.{},
};

pub const Strategy = enum { priority, round_robin };
pub const Appearance = enum { system, light, dark };
/// What the model may do in the project folder without asking.
pub const Mode = enum { supervised, accept_edits, full_access };

pub const Config = struct {
    /// In rotation order: the first healthy one answers.
    providers: []ProviderSetting = &.{},
    custom: []CustomProvider = &.{},
    mcp: []McpServer = &.{},
    agents: []Agent = &.{},
    disabled_skills: []const []const u8 = &.{},
    /// Also read skills from ~/.claude/skills.
    claude_skills: bool = false,
    strategy: Strategy = .priority,
    appearance: Appearance = .dark,
    /// The selected agent; empty for plain chat.
    agent: []const u8 = "",
    /// The pinned provider and model; empty rotates.
    pin_provider: []const u8 = "",
    pin_model: []const u8 = "",
    tray: bool = true,
    /// How hard reasoning models should think: "", "low", "medium" or
    /// "high". Empty says nothing, so the provider's own default holds.
    effort: []const u8 = "",
    /// What voice input uses: "" is off (the default), "system" the
    /// platform's recognition, "online" a service, else a downloaded model.
    speech_model: []const u8 = "",
    /// The online service's address and model. Its key is in the store.
    speech_url: []const u8 = "",
    speech_online_model: []const u8 = "",
    /// The project folder the coding tools work in; empty offers none.
    folder: []const u8 = "",
    mode: Mode = .supervised,
};

pub const file_name = "config.json";

/// Owns the config and everything it points at in one arena; a change
/// builds a new arena, so nothing accumulates.
pub const Store = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    value: Config = .{},
    /// Earlier configs, kept until `collect`: a frame being drawn may still
    /// point into the one a click just replaced.
    retired: std.ArrayList(std.heap.ArenaAllocator) = .empty,
    root: files.Root,
    /// Set when the file was there but unreadable: saving would destroy it.
    broken: bool = false,

    pub fn load(gpa: std.mem.Allocator, root: files.Root) !Store {
        var s: Store = .{ .gpa = gpa, .arena = .init(gpa), .root = root };
        errdefer s.arena.deinit();
        if (try root.read(gpa, file_name, 4 << 20)) |bytes| {
            defer gpa.free(bytes);
            if (util.fromJson(Config, s.arena.allocator(), bytes)) |v| {
                s.value = v;
            } else |_| {
                s.broken = true;
                // Kept for the user to repair.
                try root.write(file_name ++ ".broken", bytes);
            }
        }
        return s;
    }

    pub fn deinit(s: *Store) void {
        s.collect();
        s.retired.deinit(s.gpa);
        s.arena.deinit();
    }

    /// Frees replaced configs. Call when nothing points into them: at the
    /// start of a frame.
    pub fn collect(s: *Store) void {
        for (s.retired.items) |*a| a.deinit();
        s.retired.clearRetainingCapacity();
    }

    /// Takes `next` (which may point into the current arena) as the config
    /// and writes it.
    pub fn commit(s: *Store, next: Config) !void {
        const bytes = try std.json.Stringify.valueAlloc(s.gpa, next, .{ .whitespace = .indent_2 });
        defer s.gpa.free(bytes);
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        errdefer arena.deinit();
        const copy = try util.fromJson(Config, arena.allocator(), bytes);
        try s.root.write(file_name, bytes);
        try s.retired.append(s.gpa, s.arena);
        s.arena = arena;
        s.value = copy;
        s.broken = false;
    }

    pub fn setting(s: *const Store, id: []const u8) ?ProviderSetting {
        for (s.value.providers) |p| if (std.mem.eql(u8, p.id, id)) return p;
        return null;
    }

    /// Adds or replaces a provider's setting, keeping its place in the order.
    pub fn putProvider(s: *Store, next: ProviderSetting) !void {
        var list: std.ArrayList(ProviderSetting) = .empty;
        defer list.deinit(s.gpa);
        try list.appendSlice(s.gpa, s.value.providers);
        for (list.items) |*p| if (std.mem.eql(u8, p.id, next.id)) {
            p.* = next;
            break;
        } else {} else try list.append(s.gpa, next);
        var v = s.value;
        v.providers = list.items;
        try s.commit(v);
    }

    /// Moves a provider one step up (earlier) or down in rotation order.
    pub fn moveProvider(s: *Store, id: []const u8, up: bool) !void {
        const list = try s.gpa.dupe(ProviderSetting, s.value.providers);
        defer s.gpa.free(list);
        for (list, 0..) |p, i| {
            if (!std.mem.eql(u8, p.id, id)) continue;
            if (up and i > 0) std.mem.swap(ProviderSetting, &list[i], &list[i - 1]);
            if (!up and i + 1 < list.len) std.mem.swap(ProviderSetting, &list[i], &list[i + 1]);
            break;
        }
        var v = s.value;
        v.providers = list;
        try s.commit(v);
    }
};

test "settings round trip, order and a broken file kept" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root: files.Root = .{ .io = std.testing.io, .dir = tmp.dir, .path = "" };
    {
        var s = try Store.load(gpa, root);
        defer s.deinit();
        try s.putProvider(.{ .id = "groq" });
        try s.putProvider(.{ .id = "google", .model = "gemini" });
        try s.putProvider(.{ .id = "groq", .enabled = false });
        const old = s.value.providers[0].id;
        try s.moveProvider("google", true);
        // Slices from before a change stay readable until collected.
        try std.testing.expectEqualStrings("groq", old);
        s.collect();
    }
    {
        var s = try Store.load(gpa, root);
        defer s.deinit();
        try std.testing.expectEqual(2, s.value.providers.len);
        try std.testing.expectEqualStrings("google", s.value.providers[0].id);
        try std.testing.expect(!s.setting("groq").?.enabled);
    }
    try root.write(file_name, "{nonsense");
    var s = try Store.load(gpa, root);
    defer s.deinit();
    try std.testing.expect(s.broken);
    const kept = (try root.read(gpa, file_name ++ ".broken", 100)).?;
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("{nonsense", kept);
}
