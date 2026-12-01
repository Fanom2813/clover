//! Model Context Protocol client: a server run as a child process (stdio) or
//! reached over streamable HTTP.
const std = @import("std");
const builtin = @import("builtin");
const net = @import("../core/net.zig");
const util = @import("../core/util.zig");
const config = @import("../core/config.zig");
const stdio = @import("stdio.zig");
const sse = @import("../core/sse.zig");

pub const protocol_version = "2025-06-18";

pub const Tool = struct {
    name: []const u8,
    description: []const u8 = "",
    /// The input's JSON Schema, as JSON.
    schema: []const u8,
};

pub const EnvVar = struct { name: []const u8, value: []const u8 };

pub const Options = struct {
    server: config.McpServer,
    /// Secrets for the server: environment variables (stdio).
    env: []const EnvVar = &.{},
    /// HTTP: sent as `Authorization: Bearer`.
    token: []const u8 = "",
    /// The process's environment, which the child inherits.
    environ: *const std.process.Environ.Map,
};

pub const Client = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Holds the server's name, tools and settings for its lifetime.
    arena: std.heap.ArenaAllocator,
    name: []const u8 = "",
    child: ?*stdio.Child = null,
    url: []const u8 = "",
    token: []const u8 = "",
    session: []const u8 = "",
    next_id: u32 = 1,
    tools: []const Tool = &.{},
    /// The server's last complaint, for the settings screen.
    err: []const u8 = "",

    pub fn connect(gpa: std.mem.Allocator, io: std.Io, opts: Options) !*Client {
        const c = try gpa.create(Client);
        c.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa) };
        errdefer c.deinit();
        const a = c.arena.allocator();
        c.name = try a.dupe(u8, opts.server.name);
        switch (opts.server.kind) {
            .stdio => {
                if (opts.server.command.len == 0) return error.NoCommand;
                c.child = try stdio.Child.spawn(gpa, io, opts.server.command, opts.environ, opts.env);
            },
            .http => {
                try net.checkUrl(opts.server.url);
                c.url = try a.dupe(u8, opts.server.url);
                c.token = try a.dupe(u8, opts.token);
            },
        }
        try c.initialize();
        c.tools = try c.listTools();
        return c;
    }

    pub fn deinit(c: *Client) void {
        if (c.child) |child| child.close();
        std.crypto.secureZero(u8, @constCast(c.token));
        c.arena.deinit();
        c.gpa.destroy(c);
    }

    fn initialize(c: *Client) !void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        _ = try c.request(arena.allocator(), "initialize",
            "{\"protocolVersion\":\"" ++ protocol_version ++ "\",\"capabilities\":{},\"clientInfo\":{\"name\":\"clover\",\"version\":\"0.1.0\"}}", 60);
        try c.notify("notifications/initialized");
    }

    fn listTools(c: *Client) ![]const Tool {
        const keep = c.arena.allocator();
        var out: std.ArrayList(Tool) = .empty;
        var cursor: []const u8 = "";
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        var page: usize = 0;
        while (page < 20) : (page += 1) {
            const a = arena.allocator();
            const params = if (cursor.len == 0) "{}" else try util.toJson(a, .{ .cursor = cursor });
            const result = try c.request(a, "tools/list", params, 30);
            if (result != .object) return error.BadResponse;
            const tools = result.object.get("tools") orelse break;
            if (tools != .array) return error.BadResponse;
            for (tools.array.items) |t| {
                if (t != .object) continue;
                const name = t.object.get("name") orelse continue;
                if (name != .string) continue;
                const desc = t.object.get("description");
                const schema = t.object.get("inputSchema");
                try out.append(keep, .{
                    .name = try keep.dupe(u8, name.string),
                    .description = if (desc != null and desc.? == .string) try keep.dupe(u8, util.clip(desc.?.string, 1024)) else "",
                    .schema = if (schema != null and schema.? == .object)
                        try std.json.Stringify.valueAlloc(keep, schema.?, .{})
                    else
                        "{\"type\":\"object\",\"properties\":{}}",
                });
                if (out.items.len == 256) return out.items;
            }
            const next = result.object.get("nextCursor") orelse break;
            if (next != .string or next.string.len == 0) break;
            cursor = try a.dupe(u8, next.string);
        }
        return out.items;
    }

    pub const CallResult = struct { text: []const u8, failed: bool };

    /// Runs a tool. `args` is the model's JSON object.
    pub fn call(c: *Client, arena: std.mem.Allocator, tool: []const u8, args: []const u8) !CallResult {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{}) catch return .{ .text = "The arguments were not valid JSON.", .failed = true };
        if (parsed != .object) return .{ .text = "The arguments must be a JSON object.", .failed = true };
        const params = try util.toJson(arena, .{ .name = tool, .arguments = parsed });
        const result = try c.request(arena, "tools/call", params, 120);
        return toolText(arena, result);
    }

    fn message(arena: std.mem.Allocator, id: ?u32, method: []const u8, params: ?[]const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        var w: std.json.Stringify = .{ .writer = &out.writer };
        try w.beginObject();
        try w.objectField("jsonrpc");
        try w.write("2.0");
        if (id) |n| {
            try w.objectField("id");
            try w.write(n);
        }
        try w.objectField("method");
        try w.write(method);
        if (params) |p| {
            try w.objectField("params");
            try w.print("{s}", .{p});
        }
        try w.endObject();
        return out.written();
    }

    fn notify(c: *Client, method: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const msg = try message(a, null, method, null);
        if (c.child) |child| return child.send(msg);
        const r = try c.post(a, msg, 30);
        if (r.status >= 300) return error.ServerRefused;
    }

    fn request(c: *Client, arena: std.mem.Allocator, method: []const u8, params: []const u8, timeout: u32) !std.json.Value {
        const id = c.next_id;
        c.next_id += 1;
        const msg = try message(arena, id, method, params);
        if (c.child) |child| {
            try child.send(msg);
            const watch = try child.watch(timeout);
            defer watch.done();
            // Skip notifications and log lines until our answer.
            var skipped: usize = 0;
            while (skipped < 10_000) : (skipped += 1) {
                const line = try child.receive(arena);
                const v = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch continue;
                if (v != .object) continue;
                if (v.object.get("method")) |m| {
                    // A request from the server: answer ping, refuse the rest.
                    if (v.object.get("id")) |rid| {
                        const ping = m == .string and std.mem.eql(u8, m.string, "ping");
                        const rid_json = try std.json.Stringify.valueAlloc(arena, rid, .{});
                        const reply = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{s},{s}}}", .{ rid_json, if (ping) "\"result\":{}" else "\"error\":{\"code\":-32601,\"message\":\"not supported\"}" });
                        try child.send(reply);
                    }
                    continue;
                }
                if (!idMatches(v, id)) continue;
                return c.unwrap(v);
            }
            return error.NoAnswer;
        }
        const r = try c.post(arena, msg, timeout);
        if (r.status == 401 or r.status == 403) return error.Unauthorized;
        if (r.status >= 300) return error.ServerRefused;
        const v = try responseFor(arena, r.body, r.event_stream, id);
        return c.unwrap(v);
    }

    fn unwrap(c: *Client, v: std.json.Value) !std.json.Value {
        if (v.object.get("error")) |e| {
            if (e == .object) if (e.object.get("message")) |m| if (m == .string) {
                c.err = try c.arena.allocator().dupe(u8, util.clip(m.string, 200));
            };
            return error.ServerError;
        }
        return v.object.get("result") orelse error.BadResponse;
    }

    const Posted = struct { status: u16, body: []const u8, event_stream: bool };

    fn post(c: *Client, arena: std.mem.Allocator, msg: []const u8, timeout: u32) !Posted {
        var headers: std.ArrayList(net.Header) = .empty;
        try headers.appendSlice(arena, &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Accept", .value = "application/json, text/event-stream" },
            .{ .name = "MCP-Protocol-Version", .value = protocol_version },
        });
        if (c.session.len > 0) try headers.append(arena, .{ .name = "Mcp-Session-Id", .value = c.session });
        if (c.token.len > 0) try headers.append(arena, .{ .name = "Authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{c.token}) });
        const Collect = struct {
            client: *Client,
            arena: std.mem.Allocator,
            out: std.ArrayList(u8) = .empty,
            event_stream: bool = false,
            fn header(p: *anyopaque, name: []const u8, value: []const u8) void {
                const s: *@This() = @ptrCast(@alignCast(p));
                if (std.ascii.eqlIgnoreCase(name, "content-type")) s.event_stream = std.ascii.findIgnoreCase(value, "event-stream") != null;
                if (std.ascii.eqlIgnoreCase(name, "mcp-session-id") and value.len < 256)
                    s.client.session = s.client.arena.allocator().dupe(u8, value) catch "";
            }
            fn data(p: *anyopaque, _: u16, bytes: []const u8) bool {
                const s: *@This() = @ptrCast(@alignCast(p));
                if (s.out.items.len + bytes.len > 8 << 20) return false;
                s.out.appendSlice(s.arena, bytes) catch return false;
                return true;
            }
        };
        var s: Collect = .{ .client = c, .arena = arena };
        const status = try net.stream(c.gpa, .{ .method = "POST", .url = c.url, .headers = headers.items, .body = msg, .idle_timeout = timeout }, .{ .ctx = &s, .header = Collect.header, .data = Collect.data });
        return .{ .status = status, .body = s.out.items, .event_stream = s.event_stream };
    }
};

fn idMatches(v: std.json.Value, id: u32) bool {
    const got = v.object.get("id") orelse return false;
    return got == .integer and got.integer == id;
}

/// The JSON-RPC response with `id` in an HTTP body, plain or event stream.
fn responseFor(arena: std.mem.Allocator, body: []const u8, event_stream: bool, id: u32) !std.json.Value {
    if (!event_stream) {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
        if (v != .object or !idMatches(v, id)) return error.BadResponse;
        return v;
    }
    const Find = struct {
        arena: std.mem.Allocator,
        id: u32,
        found: ?std.json.Value = null,
        fn on(s: *@This(), data: []const u8) anyerror!void {
            const v = std.json.parseFromSliceLeaky(std.json.Value, s.arena, data, .{ .allocate = .alloc_always }) catch return;
            if (v == .object and v.object.get("method") == null and idMatches(v, s.id)) s.found = v;
        }
    };
    var f: Find = .{ .arena = arena, .id = id };
    var p: sse.Parser = .{};
    defer p.deinit(arena);
    try p.feed(arena, body, &f, Find.on);
    try p.feed(arena, "\n\n", &f, Find.on);
    return f.found orelse error.NoAnswer;
}

fn toolText(arena: std.mem.Allocator, result: std.json.Value) !Client.CallResult {
    if (result != .object) return error.BadResponse;
    const failed = if (result.object.get("isError")) |e| e == .bool and e.bool else false;
    var out: std.ArrayList(u8) = .empty;
    if (result.object.get("content")) |content| if (content == .array) for (content.array.items) |item| {
        if (item != .object) continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        const text = item.object.get("text");
        if (text != null and text.? == .string) {
            try out.appendSlice(arena, text.?.string);
        } else if (item.object.get("type")) |t| if (t == .string) try out.print(arena, "[{s} content not shown]", .{t.string});
    };
    if (out.items.len == 0) if (result.object.get("structuredContent")) |s| try out.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, s, .{}));
    // A tool that returns megabytes would swamp any model's context.
    return .{ .text = util.clip(out.items, 48 * 1024), .failed = failed };
}

test "tool results and event-stream responses" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"x\"}\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"image\"}],\"isError\":true}}\n\n";
    const v = try responseFor(a, body, true, 3);
    const r = try toolText(a, v.object.get("result").?);
    try std.testing.expect(r.failed);
    try std.testing.expectEqualStrings("a\n[image content not shown]", r.text);
    try std.testing.expectError(error.NoAnswer, responseFor(a, body, true, 4));
}
