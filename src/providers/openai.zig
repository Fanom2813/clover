//! The OpenAI Chat Completions protocol, which every callable provider in the
//! catalog speaks: building requests and reading streamed answers.
const std = @import("std");
const history = @import("../core/history.zig");
const util = @import("../core/util.zig");

pub const Tool = struct {
    name: []const u8,
    description: []const u8 = "",
    /// The tool's JSON Schema, as JSON.
    schema: []const u8 = "{\"type\":\"object\",\"properties\":{}}",
};

pub const Request = struct {
    model: []const u8,
    system: []const u8 = "",
    messages: []const history.Message,
    tools: []const Tool = &.{},
    /// Ask for token usage in the stream (not every provider accepts it).
    usage: bool = true,
    /// `reasoning_effort`, when the user chose one.
    effort: []const u8 = "",
};

pub fn body(gpa: std.mem.Allocator, req: Request) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var w: std.json.Stringify = .{ .writer = &out.writer };
    try w.beginObject();
    try field(&w, "model", req.model);
    try field(&w, "stream", true);
    if (req.usage) {
        try w.objectField("stream_options");
        try w.write(.{ .include_usage = true });
    }
    if (req.effort.len > 0) try field(&w, "reasoning_effort", req.effort);
    try w.objectField("messages");
    try w.beginArray();
    if (req.system.len > 0) try w.write(.{ .role = "system", .content = req.system });
    for (req.messages, 0..) |m, i| {
        // A failed or empty turn is not part of what the model said.
        if (m.failed) continue;
        switch (m.role) {
            .user => try user(gpa, &w, m),
            .tool => if (answers(req.messages, i)) try w.write(.{ .role = "tool", .tool_call_id = m.call_id, .content = m.content }),
            .assistant => {
                // Calls without every result would be refused by the API.
                const calls = if (complete(req.messages, i)) m.calls else &.{};
                if (m.content.len == 0 and calls.len == 0) continue;
                try w.beginObject();
                try field(&w, "role", "assistant");
                try field(&w, "content", m.content);
                if (calls.len > 0) {
                    try w.objectField("tool_calls");
                    try w.beginArray();
                    for (calls) |c| try w.write(.{ .id = c.id, .type = "function", .function = .{ .name = c.name, .arguments = c.arguments } });
                    try w.endArray();
                }
                try w.endObject();
            },
        }
    }
    try w.endArray();
    if (req.tools.len > 0) {
        try w.objectField("tools");
        try w.beginArray();
        for (req.tools) |t| {
            try w.beginObject();
            try field(&w, "type", "function");
            try w.objectField("function");
            try w.beginObject();
            try field(&w, "name", t.name);
            try field(&w, "description", util.clip(t.description, 1024));
            try w.objectField("parameters");
            try w.print("{s}", .{t.schema});
            try w.endObject();
            try w.endObject();
        }
        try w.endArray();
    }
    try w.endObject();
    return out.toOwnedSlice();
}

/// A user message: text files quoted after what was typed, pictures as
/// image parts. Without pictures the content stays a plain string, which
/// every server takes.
fn user(gpa: std.mem.Allocator, w: *std.json.Stringify, m: history.Message) !void {
    if (m.files.len == 0) return w.write(.{ .role = "user", .content = m.content });
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, m.content);
    var pictures = false;
    for (m.files) |f| {
        if (f.mime.len > 0) {
            pictures = true;
            continue;
        }
        try text.print(gpa, "{s}File: {s}\n```\n{s}\n```", .{ if (text.items.len > 0) "\n\n" else "", f.name, f.data });
    }
    if (!pictures) return w.write(.{ .role = "user", .content = text.items });
    try w.beginObject();
    try field(w, "role", "user");
    try w.objectField("content");
    try w.beginArray();
    if (text.items.len > 0) try w.write(.{ .type = "text", .text = text.items });
    for (m.files) |f| {
        if (f.mime.len == 0) continue;
        const url = try std.fmt.allocPrint(gpa, "data:{s};base64,{s}", .{ f.mime, f.data });
        defer gpa.free(url);
        try w.write(.{ .type = "image_url", .image_url = .{ .url = url } });
    }
    try w.endArray();
    try w.endObject();
}

fn field(w: *std.json.Stringify, name: []const u8, value: anytype) !void {
    try w.objectField(name);
    try w.write(value);
}

/// Whether every call of the assistant message at `i` has a result after it.
fn complete(messages: []const history.Message, i: usize) bool {
    outer: for (messages[i].calls) |c| {
        for (messages[i + 1 ..]) |m| {
            if (m.role != .tool) break;
            if (std.mem.eql(u8, m.call_id, c.id)) continue :outer;
        }
        return false;
    }
    return true;
}

fn answers(messages: []const history.Message, i: usize) bool {
    var j = i;
    while (j > 0) {
        j -= 1;
        if (messages[j].role == .tool) continue;
        return messages[j].role == .assistant and !messages[j].failed and complete(messages, j);
    }
    return false;
}

const Chunk = struct {
    choices: ?[]const Choice = null,
    usage: ?Usage = null,
    x_groq: ?struct { usage: ?Usage = null } = null,
    @"error": ?std.json.Value = null,
    model: ?[]const u8 = null,

    const Choice = struct {
        delta: ?Delta = null,
        message: ?Delta = null,
        finish_reason: ?[]const u8 = null,
    };
    const Delta = struct {
        content: ?std.json.Value = null,
        reasoning_content: ?[]const u8 = null,
        reasoning: ?[]const u8 = null,
        tool_calls: ?[]const CallDelta = null,
    };
    const CallDelta = struct {
        index: ?u32 = null,
        id: ?[]const u8 = null,
        function: ?struct { name: ?[]const u8 = null, arguments: ?[]const u8 = null } = null,
    };
    const Usage = struct { prompt_tokens: ?u64 = null, completion_tokens: ?u64 = null };
};

const PendingCall = struct {
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    args: std.ArrayList(u8) = .empty,
};

/// An answer being put together from its chunks.
pub const Answer = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    /// For one chunk's parse, reset after each: memory does not grow with
    /// the number of chunks.
    scratch: std.heap.ArenaAllocator,
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    pending: std.ArrayList(PendingCall) = .empty,
    tokens_in: ?u64 = null,
    tokens_out: ?u64 = null,
    finished: bool = false,
    received: usize = 0,
    /// The provider's words, when the stream carried an error.
    err: []const u8 = "",

    pub const max_response = 16 << 20;

    pub const Piece = struct { content: []const u8 = "", reasoning: []const u8 = "" };

    pub fn init(gpa: std.mem.Allocator) Answer {
        return .{ .gpa = gpa, .arena = .init(gpa), .scratch = .init(gpa) };
    }

    pub fn deinit(a: *Answer) void {
        a.content.deinit(a.gpa);
        a.reasoning.deinit(a.gpa);
        for (a.pending.items) |*p| {
            p.id.deinit(a.gpa);
            p.name.deinit(a.gpa);
            p.args.deinit(a.gpa);
        }
        a.pending.deinit(a.gpa);
        a.scratch.deinit();
        a.arena.deinit();
    }

    /// Requested buffer capacities; excludes allocator bookkeeping.
    pub fn retainedBytes(a: *const Answer) usize {
        var bytes = a.arena.queryCapacity() + a.scratch.queryCapacity() + a.content.capacity + a.reasoning.capacity + a.pending.capacity * @sizeOf(PendingCall);
        for (a.pending.items) |p| bytes += p.id.capacity + p.name.capacity + p.args.capacity;
        return bytes;
    }

    pub fn empty(a: *const Answer) bool {
        return a.content.items.len == 0 and a.pending.items.len == 0 and a.reasoning.items.len == 0;
    }

    /// Takes one event's data and returns the text it added.
    pub fn event(a: *Answer, data: []const u8) !Piece {
        if (std.mem.eql(u8, data, "[DONE]")) {
            a.finished = true;
            return .{};
        }
        if (data.len > max_response - a.received) return error.ResponseTooLarge;
        a.received += data.len;
        _ = a.scratch.reset(.retain_capacity);
        const al = a.arena.allocator();
        const chunk = try util.fromJson(Chunk, a.scratch.allocator(), data);
        if (chunk.@"error") |e| if (e != .null) {
            a.err = try al.dupe(u8, errorText(e));
            return error.ProviderError;
        };
        if (chunk.usage orelse if (chunk.x_groq) |g| g.usage else null) |u| {
            if (u.prompt_tokens) |n| a.tokens_in = n;
            if (u.completion_tokens) |n| a.tokens_out = n;
        }
        const choices = chunk.choices orelse return .{};
        if (choices.len == 0) return .{};
        if (choices[0].finish_reason != null) a.finished = true;
        const delta = choices[0].delta orelse choices[0].message orelse return .{};
        var piece: Piece = .{};
        if (delta.content) |c| if (c == .string and c.string.len > 0) {
            const at = a.content.items.len;
            try a.content.appendSlice(a.gpa, c.string);
            piece.content = a.content.items[at..];
        };
        if (delta.reasoning_content orelse delta.reasoning) |r| if (r.len > 0) {
            const at = a.reasoning.items.len;
            try a.reasoning.appendSlice(a.gpa, r);
            piece.reasoning = a.reasoning.items[at..];
        };
        if (delta.tool_calls) |deltas| for (deltas, 0..) |c, i| {
            const index = c.index orelse i;
            if (index >= 64) return error.ProviderError;
            while (a.pending.items.len <= index) try a.pending.append(a.gpa, .{});
            const p = &a.pending.items[index];
            if (c.id) |id| if (p.id.items.len == 0) try p.id.appendSlice(a.gpa, id);
            if (c.function) |f| {
                if (f.name) |n| if (p.name.items.len == 0) try p.name.appendSlice(a.gpa, n);
                if (f.arguments) |s| try p.args.appendSlice(a.gpa, s);
            }
        };
        return piece;
    }

    /// The tool calls asked for, in the answer's memory.
    pub fn calls(a: *Answer) ![]history.ToolCall {
        const al = a.arena.allocator();
        var out: std.ArrayList(history.ToolCall) = .empty;
        for (a.pending.items, 0..) |p, i| {
            if (p.name.items.len == 0) continue;
            try out.append(al, .{
                .id = if (p.id.items.len > 0) p.id.items else try std.fmt.allocPrint(al, "call_{d}", .{i}),
                .name = p.name.items,
                .arguments = if (p.args.items.len > 0) p.args.items else "{}",
            });
        }
        return out.items;
    }
};

fn errorText(v: std.json.Value) []const u8 {
    switch (v) {
        .string => |s| return s,
        .object => |o| if (o.get("message")) |m| if (m == .string) return m.string,
        else => {},
    }
    return "the provider reported an error";
}

/// The message in an error response's body, whatever its shape.
pub fn errorMessage(arena: std.mem.Allocator, response: []const u8) []const u8 {
    var v = std.json.parseFromSliceLeaky(std.json.Value, arena, response, .{}) catch return util.clip(std.mem.trim(u8, response, " \r\n"), 300);
    if (v == .array and v.array.items.len > 0) v = v.array.items[0];
    if (v == .object) {
        if (v.object.get("error")) |e| return util.clip(errorText(e), 300);
        for ([_][]const u8{ "message", "detail" }) |k| if (v.object.get(k)) |m| if (m == .string) return util.clip(m.string, 300);
    }
    return util.clip(response, 300);
}

/// What a model costs, by the provider's own list.
pub const Price = enum { unknown, free, paid };

/// A model as the provider lists it. 0 and `unknown`: it did not say.
pub const Found = struct {
    id: []const u8,
    context: u32 = 0,
    price: Price = .unknown,
};

/// Reads `GET /models`. Providers differ in what they add to the id.
pub fn modelList(arena: std.mem.Allocator, response: []const u8) ![]const Found {
    const Value = std.json.Value;
    const root = try std.json.parseFromSliceLeaky(Value, arena, response, .{});
    const items: Value = switch (root) {
        .array => root,
        .object => |o| o.get("data") orelse o.get("models") orelse return error.NoModels,
        else => return error.NoModels,
    };
    if (items != .array) return error.NoModels;
    var out: std.ArrayList(Found) = .empty;
    for (items.array.items) |m| {
        if (m != .object) continue;
        const named = m.object.get("id") orelse m.object.get("name") orelse continue;
        if (named != .string) continue;
        var id = named.string;
        // Google lists "models/<id>".
        if (std.mem.startsWith(u8, id, "models/")) id = id["models/".len..];
        if (id.len == 0 or id.len > 160) continue;
        try out.append(arena, .{ .id = id, .context = contextOf(m), .price = priceOf(m) });
        if (out.items.len == 2000) break;
    }
    return out.items;
}

fn contextOf(m: std.json.Value) u32 {
    for ([_][]const u8{ "context_length", "context_window", "max_context_length", "max_input_tokens" }) |name| {
        const v = m.object.get(name) orelse continue;
        if (v == .integer and v.integer > 0 and v.integer <= std.math.maxInt(u32)) return @intCast(v.integer);
    }
    return 0;
}

/// Free only if every price stated is zero.
fn priceOf(m: std.json.Value) Price {
    const pricing = m.object.get("pricing") orelse return .unknown;
    if (pricing != .object) return .unknown;
    var stated = false;
    for ([_][]const u8{ "prompt", "completion", "input", "output", "input_price", "output_price" }) |name| {
        const v = pricing.object.get(name) orelse continue;
        const n: f64 = switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |f| f,
            .string => |s| std.fmt.parseFloat(f64, s) catch continue,
            else => continue,
        };
        // A negative price is a router's "it depends".
        if (n != 0) return if (n > 0) .paid else .unknown;
        stated = true;
    }
    return if (stated) .free else .unknown;
}

test "a streamed answer with text, reasoning, usage and a split tool call" {
    var a: Answer = .init(std.testing.allocator);
    defer a.deinit();
    _ = try a.event("{\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":null,\"reasoning_content\":\"hm\"}}]}");
    const p = try a.event("{\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}");
    try std.testing.expectEqualStrings("Hel", p.content);
    _ = try a.event("{\"choices\":[{\"delta\":{\"content\":\"lo\",\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"f\",\"arguments\":\"{\\\"x\\\":\"}}]}}]}");
    _ = try a.event("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"1}\"}}]},\"finish_reason\":\"tool_calls\"}]}");
    _ = try a.event("{\"choices\":[],\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":2}}");
    try std.testing.expect(a.finished);
    try std.testing.expectEqualStrings("Hello", a.content.items);
    try std.testing.expectEqualStrings("hm", a.reasoning.items);
    try std.testing.expectEqual(4, a.tokens_in.?);
    const calls = try a.calls();
    try std.testing.expectEqualStrings("{\"x\":1}", calls[0].arguments);
    try std.testing.expectError(error.ProviderError, a.event("{\"error\":{\"message\":\"boom\"}}"));
    try std.testing.expectEqualStrings("boom", a.err);
}

test "request body escapes text and drops unanswered tool calls" {
    const gpa = std.testing.allocator;
    const call = [_]history.ToolCall{.{ .id = "c1", .name = "f", .arguments = "{}" }};
    const bytes = try body(gpa, .{ .model = "m", .system = "s", .messages = &.{
        .{ .role = .user, .content = "q\"\n" },
        .{ .role = .assistant, .calls = &call },
        .{ .role = .user, .content = "again" },
        .{ .role = .assistant, .content = "x", .calls = &call },
        .{ .role = .tool, .call_id = "c1", .content = "r" },
        .{ .role = .assistant, .content = "bad", .failed = true },
    }, .tools = &.{.{ .name = "f", .schema = "{\"type\":\"object\"}" }} });
    defer gpa.free(bytes);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{});
    const msgs = v.object.get("messages").?.array.items;
    try std.testing.expectEqual(5, msgs.len);
    try std.testing.expectEqualStrings("q\"\n", msgs[1].object.get("content").?.string);
    try std.testing.expectEqualStrings("tool", msgs[4].object.get("role").?.string);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "bad") == null);
}

test "error and model list shapes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("no", errorMessage(a, "[{\"error\":{\"message\":\"no\"}}]"));
    try std.testing.expectEqualStrings("d", errorMessage(a, "{\"detail\":\"d\"}"));
    try std.testing.expectEqualStrings("plain", errorMessage(a, "plain\n"));
    const ids = try modelList(a, "{\"data\":[{\"id\":\"models/g\"},{\"id\":\"b\"}]}");
    try std.testing.expectEqualStrings("g", ids[0].id);
    try std.testing.expectEqual(2, ids.len);
    const priced = try modelList(a, "[{\"id\":\"z\",\"context_length\":4096,\"pricing\":{\"prompt\":\"0\",\"completion\":\"0\"}},{\"id\":\"p\",\"max_context_length\":9,\"pricing\":{\"input\":0,\"output\":0.5}},{\"id\":\"r\",\"pricing\":{\"prompt\":\"-1\"}}]");
    try std.testing.expect(priced[0].price == .free and priced[0].context == 4096);
    try std.testing.expect(priced[1].price == .paid and priced[1].context == 9);
    try std.testing.expect(priced[2].price == .unknown);
}

test "a reasoning effort is sent only when chosen" {
    const gpa = std.testing.allocator;
    const without = try body(gpa, .{ .model = "m", .messages = &.{} });
    defer gpa.free(without);
    try std.testing.expect(std.mem.indexOf(u8, without, "reasoning_effort") == null);
    const with = try body(gpa, .{ .model = "m", .messages = &.{}, .effort = "high" });
    defer gpa.free(with);
    try std.testing.expect(std.mem.indexOf(u8, with, "\"reasoning_effort\":\"high\"") != null);
}

test "attached files reach the model" {
    const gpa = std.testing.allocator;
    const text = try body(gpa, .{ .model = "m", .messages = &.{.{ .role = .user, .content = "look", .files = &.{.{ .name = "a.txt", .data = "inside" }} }} });
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"content\":\"look\\n\\nFile: a.txt\\n```\\ninside\\n```\"") != null);
    const picture = try body(gpa, .{ .model = "m", .messages = &.{.{ .role = .user, .files = &.{.{ .name = "p.png", .mime = "image/png", .data = "QUJD" }} }} });
    defer gpa.free(picture);
    try std.testing.expect(std.mem.indexOf(u8, picture, "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,QUJD\"}}") != null);
}

test "invalid JSON and aggregate response overflow are errors" {
    var a = Answer.init(std.testing.allocator);
    defer a.deinit();
    try std.testing.expectError(error.UnexpectedEndOfInput, a.event("{"));
    a.received = Answer.max_response - 1;
    try std.testing.expectError(error.ResponseTooLarge, a.event("{}"));
}

test "answer growing buffers clean up after every allocation failure" {
    const S = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var a = Answer.init(gpa);
            defer a.deinit();
            for (0..20) |_| _ = try a.event("{\"choices\":[{\"delta\":{\"content\":\"hello\",\"reasoning\":\"think\",\"tool_calls\":[{\"index\":0,\"id\":\"id\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}");
            _ = try a.calls();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, S.run, .{});
}
