//! The tools a turn offers the model: the enabled MCP servers' and the
//! skills'. Servers stay connected between turns.
const std = @import("std");
const mcp = @import("../mcp/client.zig");
const skills = @import("../skills/skills.zig");
const openai = @import("../providers/openai.zig");
const config = @import("../core/config.zig");
const coding = @import("../agent/coding.zig");
const secrets = @import("../core/secrets.zig");
const util = @import("../core/util.zig");

pub const Target = union(enum) {
    mcp: struct { client: *mcp.Client, tool: []const u8 },
    use_skill,
    read_skill_file,
    run_skill_script,
    coding: coding.Kind,
};

pub const Set = struct {
    tools: std.ArrayList(openai.Tool) = .empty,
    targets: std.ArrayList(Target) = .empty,

    pub fn find(s: *const Set, name: []const u8) ?Target {
        for (s.tools.items, s.targets.items) |t, target| if (std.mem.eql(u8, t.name, name)) return target;
        return null;
    }

    fn add(s: *Set, a: std.mem.Allocator, tool: openai.Tool, target: Target) !void {
        if (s.tools.items.len >= 128 or s.find(tool.name) != null) return;
        try s.tools.append(a, tool);
        try s.targets.append(a, target);
    }
};

/// `server__tool`, in the characters and length the APIs accept.
pub fn toolName(a: std.mem.Allocator, server: []const u8, tool: []const u8) ![]u8 {
    const joined = try std.fmt.allocPrint(a, "{s}__{s}", .{ server, tool });
    for (joined) |*ch| if (!std.ascii.isAlphanumeric(ch.*) and ch.* != '-') {
        ch.* = '_';
    };
    return joined[0..@min(joined.len, 64)];
}

pub fn addSkills(set: *Set, a: std.mem.Allocator, available: []const skills.Skill) !void {
    if (available.len == 0) return;
    try set.add(a, .{ .name = "use_skill", .description = "Load a skill's full instructions before doing a task it covers.", .schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}},\"required\":[\"name\"]}" }, .use_skill);
    try set.add(a, .{ .name = "read_skill_file", .description = "Read a file that a skill's instructions refer to.", .schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}},\"required\":[\"name\",\"path\"]}" }, .read_skill_file);
    try set.add(a, .{ .name = "run_skill_script", .description = "Run a script that ships with a skill. The user is asked first.", .schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"},\"script\":{\"type\":\"string\"},\"args\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}},\"required\":[\"name\",\"script\"]}" }, .run_skill_script);
}

pub fn addCoding(set: *Set, a: std.mem.Allocator) !void {
    for (coding.definitions) |d| try set.add(a, d.tool, .{ .coding = d.kind });
}

/// Connected servers, kept until their settings change.
pub const Pool = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    clients: std.ArrayList(Entry) = .empty,
    mutex: std.Io.Mutex = .init,

    const Entry = struct { key: []u8, client: *mcp.Client };

    pub fn deinit(p: *Pool) void {
        p.clear();
        p.clients.deinit(p.gpa);
    }

    pub fn clear(p: *Pool) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        for (p.clients.items) |e| {
            e.client.deinit();
            p.gpa.free(e.key);
        }
        p.clients.clearRetainingCapacity();
    }

    pub fn account(a: std.mem.Allocator, server: []const u8, variable: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "mcp:{s}:{s}", .{ server, variable });
    }

    /// The server's connection, made if there is none for these settings.
    pub fn get(p: *Pool, server: config.McpServer) !*mcp.Client {
        const key = try util.toJson(p.gpa, server);
        errdefer p.gpa.free(key);
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        for (p.clients.items) |e| if (std.mem.eql(u8, e.key, key)) {
            p.gpa.free(key);
            return e.client;
        };
        var arena: std.heap.ArenaAllocator = .init(p.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var env: std.ArrayList(mcp.EnvVar) = .empty;
        defer for (env.items) |v| std.crypto.secureZero(u8, @constCast(v.value));
        for (server.env) |name| {
            const value = try secrets.get(a, try account(a, server.name, name)) orelse return error.MissingSecret;
            try env.append(a, .{ .name = name, .value = value });
        }
        var token: []u8 = &.{};
        defer std.crypto.secureZero(u8, token);
        if (server.kind == .http) token = try secrets.get(a, try account(a, server.name, "token")) orelse &.{};
        const client = try mcp.Client.connect(p.gpa, p.io, .{ .server = server, .env = env.items, .token = token, .environ = p.environ });
        errdefer client.deinit();
        try p.clients.append(p.gpa, .{ .key = key, .client = client });
        return client;
    }

    /// Drops a connection that failed, so the next use starts afresh.
    pub fn drop(p: *Pool, client: *mcp.Client) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        for (p.clients.items, 0..) |e, i| if (e.client == client) {
            _ = p.clients.orderedRemove(i);
            client.deinit();
            p.gpa.free(e.key);
            return;
        };
    }

    pub fn addTools(p: *Pool, set: *Set, a: std.mem.Allocator, server: config.McpServer) !void {
        const client = try p.get(server);
        for (client.tools) |t| try set.add(a, .{ .name = try toolName(a, server.name, t.name), .description = t.description, .schema = t.schema }, .{ .mcp = .{ .client = client, .tool = t.name } });
    }
};

test "tool names are safe" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("fs__read_file_v2", try toolName(arena.allocator(), "fs", "read.file/v2"));
    const long: [40]u8 = @splat(97);
    try std.testing.expectEqual(64, (try toolName(arena.allocator(), &long, &long)).len);
}
