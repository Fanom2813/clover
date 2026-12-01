//! Conversations: one append-only JSON-lines file each. The first line names
//! it; each further line is a message. Only the open conversation is in memory.
const std = @import("std");
const files = @import("files.zig");
const util = @import("util.zig");
const Attachment = @import("attach.zig").Attachment;

pub const Role = enum { user, assistant, tool };

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments: []const u8,
};

/// Something an installed agent did with its own tools (a command, an edit,
/// a search), kept to be shown as the work log. Never sent to a model.
pub const Step = struct {
    /// The agent's own id for it, to match its end to its start.
    id: []const u8 = "",
    /// "Ran", "Edited", "Called".
    verb: []const u8,
    /// On what: the command, the files, the tool.
    what: []const u8 = "",
    /// What it gave back, cut short.
    output: []const u8 = "",
    done: bool = false,
    failed: bool = false,
};

pub const Message = struct {
    role: Role,
    content: []const u8 = "",
    reasoning: []const u8 = "",
    /// Assistant: the tools it asked for.
    calls: []const ToolCall = &.{},
    /// Assistant: what an installed agent did with its own tools.
    steps: []const Step = &.{},
    /// Tool: which call this answers, and the tool's name.
    call_id: []const u8 = "",
    name: []const u8 = "",
    provider: []const u8 = "",
    model: []const u8 = "",
    tokens_in: u64 = 0,
    tokens_out: u64 = 0,
    /// The token counts are Clover's estimate, not the provider's.
    estimated: bool = false,
    failed: bool = false,
    /// Tool: what it gave back is an error (shown so; still sent to the
    /// model, which needs to know). Not the same as `failed`.
    is_error: bool = false,
    time: i64 = 0,
    /// User: the files put into the prompt.
    files: []const Attachment = &.{},
};

pub const Meta = struct {
    id: []const u8,
    title: []const u8,
    created: i64 = 0,
    updated: i64 = 0,
};

const Header = struct { title: []const u8, created: i64 = 0 };

fn pathOf(buf: []u8, id: []const u8) ![]const u8 {
    if (!util.isSafeName(id)) return error.BadId;
    return std.fmt.bufPrint(buf, "chats/{s}.jsonl", .{id});
}

pub const Conversation = struct {
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    title: []const u8,
    messages: std.ArrayList(Message) = .empty,

    pub fn create(gpa: std.mem.Allocator, root: files.Root, id: []const u8, title: []const u8) !Conversation {
        var c: Conversation = .{ .arena = .init(gpa), .id = "", .title = "" };
        errdefer c.arena.deinit();
        const a = c.arena.allocator();
        c.id = try a.dupe(u8, id);
        c.title = try a.dupe(u8, title);
        var buf: [128]u8 = undefined;
        const line = try util.toJson(a, Header{ .title = title, .created = util.nowSec(root.io) });
        try root.appendLine(try pathOf(&buf, id), line);
        return c;
    }

    pub fn load(gpa: std.mem.Allocator, root: files.Root, id: []const u8) !Conversation {
        var c: Conversation = .{ .arena = .init(gpa), .id = "", .title = "Untitled" };
        errdefer c.arena.deinit();
        const a = c.arena.allocator();
        c.id = try a.dupe(u8, id);
        var buf: [128]u8 = undefined;
        const bytes = try root.read(gpa, try pathOf(&buf, id), 64 << 20) orelse return error.FileNotFound;
        defer gpa.free(bytes);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        if (lines.next()) |first| if (util.fromJson(Header, a, first)) |h| {
            c.title = h.title;
        } else |_| {};
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            // A line torn by a crash loses only itself.
            const m = util.fromJson(Message, a, line) catch continue;
            try c.messages.append(a, m);
        }
        return c;
    }

    pub fn deinit(c: *Conversation) void {
        c.arena.deinit();
    }

    /// Copies `m` into the conversation and appends it to the file.
    pub fn add(c: *Conversation, root: files.Root, m: Message) !void {
        const a = c.arena.allocator();
        // The JSON line is only for the file: it does not stay in memory.
        const gpa = c.arena.child_allocator;
        const line = try util.toJson(gpa, m);
        defer gpa.free(line);
        const copy = try @import("../chat/events.zig").dupe(a, m);
        try c.messages.ensureUnusedCapacity(a, 1);
        var buf: [128]u8 = undefined;
        try root.appendLine(try pathOf(&buf, c.id), line);
        c.messages.appendAssumeCapacity(copy);
    }

    /// Rewrites the file, after messages were removed.
    pub fn truncate(c: *Conversation, root: files.Root, keep: usize) !void {
        var fresh: Conversation = .{ .arena = .init(c.arena.child_allocator), .id = "", .title = "" };
        errdefer fresh.deinit();
        const al = fresh.arena.allocator();
        fresh.id = try al.dupe(u8, c.id);
        fresh.title = try al.dupe(u8, c.title);
        for (c.messages.items[0..@min(keep, c.messages.items.len)]) |m|
            try fresh.messages.append(al, try @import("../chat/events.zig").dupe(al, m));
        const gpa = c.arena.child_allocator;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const header = try util.toJson(gpa, Header{ .title = c.title, .created = util.nowSec(root.io) });
        defer gpa.free(header);
        try out.print(gpa, "{s}\n", .{header});
        for (fresh.messages.items) |m| {
            const line = try util.toJson(gpa, m);
            defer gpa.free(line);
            try out.print(gpa, "{s}\n", .{line});
        }
        var buf: [128]u8 = undefined;
        try root.write(try pathOf(&buf, c.id), out.items);
        c.deinit();
        c.* = fresh;
    }
};

/// Every conversation's name and time, newest first, read from the first
/// bytes of each file so a long history costs little.
pub fn list(arena: std.mem.Allocator, root: files.Root) ![]Meta {
    var out: std.ArrayList(Meta) = .empty;
    var dir = root.dir.openDir(root.io, "chats", .{ .iterate = true }) catch return out.items;
    defer dir.close(root.io);
    var it = dir.iterate();
    var head: [1024]u8 = undefined;
    while (try it.next(root.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const id = entry.name[0 .. entry.name.len - ".jsonl".len];
        if (!util.isSafeName(id)) continue;
        const f = dir.openFile(root.io, entry.name, .{}) catch continue;
        defer f.close(root.io);
        const stat = f.stat(root.io) catch continue;
        const n = f.readPositionalAll(root.io, &head, 0) catch continue;
        const line = head[0 .. std.mem.indexOfScalar(u8, head[0..n], '\n') orelse n];
        const h = util.fromJson(Header, arena, line) catch Header{ .title = "Untitled" };
        try out.append(arena, .{
            .id = try arena.dupe(u8, id),
            .title = h.title,
            .created = h.created,
            .updated = @intCast(@divTrunc(stat.mtime.nanoseconds, std.time.ns_per_s)),
        });
    }
    std.mem.sort(Meta, out.items, {}, struct {
        fn newer(_: void, a: Meta, b: Meta) bool {
            return a.updated > b.updated or (a.updated == b.updated and a.created > b.created);
        }
    }.newer);
    return out.items;
}

pub fn delete(root: files.Root, id: []const u8) void {
    var buf: [128]u8 = undefined;
    root.delete(pathOf(&buf, id) catch return);
}

/// A title from the first thing said.
pub fn titleFrom(text: []const u8) []const u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    const line = t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len];
    return if (line.len == 0) "New chat" else util.clip(line, 60);
}

test "a conversation survives reload, truncation and a torn line" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root: files.Root = .{ .io = std.testing.io, .dir = tmp.dir, .path = "" };
    {
        var c = try Conversation.create(gpa, root, "abc123", "Hello");
        defer c.deinit();
        try c.add(root, .{ .role = .user, .content = "hi \"there\"\nline" });
        try c.add(root, .{ .role = .assistant, .content = "yo", .provider = "groq" });
    }
    try root.appendLine("chats/abc123.jsonl", "{\"role\":\"user\",\"cont");
    {
        var c = try Conversation.load(gpa, root, "abc123");
        defer c.deinit();
        try std.testing.expectEqual(2, c.messages.items.len);
        try std.testing.expectEqualStrings("hi \"there\"\nline", c.messages.items[0].content);
        try c.truncate(root, 1);
    }
    var c = try Conversation.load(gpa, root, "abc123");
    defer c.deinit();
    try std.testing.expectEqual(1, c.messages.items.len);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const all = try list(arena.allocator(), root);
    try std.testing.expectEqual(1, all.len);
    try std.testing.expectEqualStrings("Hello", all[0].title);
    try std.testing.expectError(error.BadId, Conversation.load(gpa, root, "../config"));
}

test "truncation reclaims discarded answers and failed writes preserve memory" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root: files.Root = .{ .io = std.testing.io, .dir = tmp.dir, .path = "" };
    var c = try Conversation.create(gpa, root, "reclaim", "Test");
    defer c.deinit();
    try c.add(root, .{ .role = .user, .content = "keep" });
    const large = try gpa.alloc(u8, 256 << 10);
    defer gpa.free(large);
    @memset(large, 'x');
    try c.add(root, .{ .role = .assistant, .content = large });
    const before = c.arena.queryCapacity();
    try c.truncate(root, 1);
    try std.testing.expect(c.arena.queryCapacity() < before / 2);
    const saved_id = c.id;
    c.id = "../invalid";
    try std.testing.expectError(error.BadId, c.add(root, .{ .role = .assistant, .content = "not saved" }));
    try std.testing.expectEqual(1, c.messages.items.len);
    try std.testing.expectError(error.BadId, c.truncate(root, 0));
    try std.testing.expectEqual(1, c.messages.items.len);
    c.id = saved_id;
}
