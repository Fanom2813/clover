//! The Agent Client Protocol (https://agentclientprotocol.com), as
//! `opencode acp` and `fx acp` speak it: JSON-RPC, one session at a time.
const std = @import("std");
const cli = @import("cli.zig");

/// opencode allows most tools unless told otherwise. It is told to ask, in
/// every mode: Clover's answer is what differs, so a change of mode needs no
/// new process. Its own skills are off.
pub fn permissions(a: std.mem.Allocator, req: cli.Request) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"permission\":{\"edit\":\"ask\",\"bash\":\"ask\",\"webfetch\":\"ask\",\"external_directory\":\"ask\",\"skill\":\"deny\"");
    for (req.mcp) |m| try out.print(a, ",{f}:\"ask\"", .{std.json.fmt(try std.mem.concat(a, u8, &.{ m.name, "_*" }), .{})});
    try out.appendSlice(a, "}}");
    return out.items;
}

pub fn hello(s: *cli.Session) !void {
    _ = try call(s, "initialize", .{ .protocolVersion = 1, .clientCapabilities = .{ .fs = .{ .readTextFile = false, .writeTextFile = false } } });
}

/// Clover's MCP servers, as a session is given them. Their secrets go down
/// the pipe to opencode and nowhere else.
fn servers(s: *cli.Session) ![]const std.json.Value {
    const a = s.arena;
    var out: std.ArrayList(std.json.Value) = .empty;
    for (s.req.mcp) |m| {
        const Pair = struct { name: []const u8, value: []const u8 };
        var text: []const u8 = "";
        if (m.http) {
            const headers: []const Pair = if (m.token.len > 0) &.{.{ .name = "Authorization", .value = try std.mem.concat(a, u8, &.{ "Bearer ", m.token }) }} else &.{};
            text = try std.json.Stringify.valueAlloc(a, .{ .type = "http", .name = m.name, .url = m.url, .headers = headers }, .{});
        } else if (m.command.len > 0) {
            const env = try a.alloc(Pair, m.env.len);
            for (m.env, env) |v, *o| o.* = .{ .name = v.name, .value = v.value };
            text = try std.json.Stringify.valueAlloc(a, .{ .name = m.name, .command = m.command[0], .args = m.command[1..], .env = env }, .{});
        } else continue;
        try out.append(a, try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}));
    }
    return out.items;
}

/// A new session or an old one, in this process; the one in hand is closed
/// (opencode keeps it saved) so only one is held in memory.
pub fn conversation(s: *cli.Session, resume_id: []const u8) !void {
    if (s.id_len > 0) _ = call(s, "session/close", .{ .sessionId = s.id() }) catch {};
    s.answer.problem = "";
    const list = try servers(s);
    const opened = if (resume_id.len == 0) blk: {
        const made = try call(s, "session/new", .{ .cwd = s.req.cwd, .mcpServers = list });
        s.setId(cli.str(made, "result.sessionId"));
        break :blk made;
    } else blk: {
        const again = call(s, "session/resume", .{ .sessionId = resume_id, .cwd = s.req.cwd, .mcpServers = list }) catch return error.NotResumed;
        s.setId(resume_id);
        break :blk again;
    };
    s.told = resume_id.len > 0;
    // fx takes its permission mode per session. It is told to ask in every
    // mode, so that Clover's answer is what differs.
    if (s.req.kind == .fx) _ = try call(s, "session/set_config_option", .{ .sessionId = s.id(), .configId = "mode", .value = "ask" });
    // The model it would use by itself, to go back to.
    if (s.default_model_len == 0) if (cli.at(opened, "result.configOptions")) |options| if (options == .array) for (options.array.items) |o| {
        if (!std.mem.eql(u8, cli.str(o, "id"), "model")) continue;
        const current = cli.str(o, "currentValue");
        s.default_model_len = @min(current.len, s.default_model_buf.len);
        @memcpy(s.default_model_buf[0..s.default_model_len], current[0..s.default_model_len]);
    };
    cli.setModel(s, "");
}

/// Sets the session's model if it differs from the one wanted.
fn choose(s: *cli.Session) !void {
    const wanted = s.req.chosenModel();
    if (std.mem.eql(u8, wanted, s.model_buf[0..s.model_len])) return;
    const value = if (wanted.len > 0) wanted else s.default_model_buf[0..s.default_model_len];
    if (value.len > 0) _ = try call(s, "session/set_config_option", .{ .sessionId = s.id(), .configId = "model", .value = value });
    cli.setModel(s, wanted);
}

fn send(s: *cli.Session, method: []const u8, params: anytype) !u32 {
    s.request += 1;
    try s.send(.{ .jsonrpc = "2.0", .id = s.request, .method = method, .params = params });
    return s.request;
}

/// A request and its answer, passing over what else arrives meanwhile.
fn call(s: *cli.Session, method: []const u8, params: anytype) !cli.Value {
    const asked = try send(s, method, params);
    while (try s.next()) |m| {
        if (cli.str(m, "method").len > 0 or cli.int(m, "id") != asked) continue;
        if (cli.at(m, "error") != null) {
            try s.fail(cli.str(m, "error.message"));
            return error.Refused;
        }
        return m;
    }
    return error.Closed;
}

pub fn turn(s: *cli.Session) !void {
    try choose(s);
    // The instructions are said once; the session remembers them.
    const text = if (s.req.system.len > 0 and !s.told) try std.mem.concat(s.arena, u8, &.{ s.req.system, "\n\n", s.req.prompt }) else s.req.prompt;
    s.told = true;
    const asked = try send(s, "session/prompt", .{ .sessionId = s.id(), .prompt = .{.{ .type = "text", .text = text }} });
    while (try s.next()) |m| {
        const method = cli.str(m, "method");
        const id = cli.at(m, "id");
        if (method.len == 0) {
            if (cli.int(m, "id") != asked) continue;
            if (cli.at(m, "error") != null) return s.fail(cli.str(m, "error.message"));
            if (cli.int(m, "result.usage.inputTokens")) |n| s.answer.tokens_in = @intCast(@max(n + (cli.int(m, "result.usage.cachedReadTokens") orelse 0), 0));
            if (cli.int(m, "result.usage.outputTokens")) |n| s.answer.tokens_out = @intCast(@max(n, 0));
            if (std.mem.eql(u8, cli.str(m, "result.stopReason"), "refusal")) try s.fail("the model refused");
            s.answer.finished = true;
            return;
        } else if (id) |request| {
            if (std.mem.eql(u8, method, "session/request_permission")) {
                const input = cli.at(m, "params.toolCall.rawInput") orelse cli.Value{ .null = {} };
                const command = cli.str(input, "command");
                const detail = if (command.len > 0) command else try std.json.Stringify.valueAlloc(s.line.allocator(), input, .{});
                const title = cli.str(m, "params.toolCall.title");
                const external = for (s.req.mcp) |server| {
                    if (std.mem.startsWith(u8, title, server.name)) break true;
                } else false;
                // Edits in the folder need no question when they are accepted.
                const edit = s.req.project and s.req.mode == .accept_edits and std.mem.eql(u8, cli.str(m, "params.toolCall.kind"), "edit");
                const wanted = if (edit or s.allow(title, detail, external)) "allow_once" else "reject_once";
                var chosen: []const u8 = "";
                if (cli.at(m, "params.options")) |options| if (options == .array) for (options.array.items) |o| {
                    if (std.mem.eql(u8, cli.str(o, "kind"), wanted)) chosen = cli.str(o, "optionId");
                };
                try s.send(.{ .jsonrpc = "2.0", .id = request, .result = .{ .outcome = .{ .outcome = "selected", .optionId = chosen } } });
            } else try s.send(.{ .jsonrpc = "2.0", .id = request, .@"error" = .{ .code = -32601, .message = "unsupported" } });
        } else if (std.mem.eql(u8, method, "session/update")) {
            const kind = cli.str(m, "params.update.sessionUpdate");
            if (std.mem.eql(u8, kind, "agent_message_chunk")) {
                try s.say(cli.str(m, "params.update.content.text"));
            } else if (std.mem.eql(u8, kind, "agent_thought_chunk")) {
                try s.think(cli.str(m, "params.update.content.text"));
            } else if (std.mem.eql(u8, kind, "tool_call") or std.mem.eql(u8, kind, "tool_call_update")) {
                const u = cli.at(m, "params.update") orelse continue;
                const tool_call = cli.str(u, "toolCallId");
                const title = cli.str(u, "title");
                const status = cli.str(u, "status");
                if (std.mem.eql(u8, kind, "tool_call")) {
                    try s.paragraph();
                    try s.begin(tool_call, verbOf(cli.str(u, "kind")), title);
                }
                if (std.mem.eql(u8, status, "completed") or std.mem.eql(u8, status, "failed"))
                    try s.end(tool_call, verbOf(cli.str(u, "kind")), title, try toolText(s, u), std.mem.eql(u8, status, "failed"));
            }
        }
    }
}

/// The work log's word for an ACP tool kind.
fn verbOf(kind: []const u8) []const u8 {
    const words = [_][2][]const u8{
        .{ "execute", "Ran" },     .{ "edit", "Edited" },   .{ "read", "Read" },
        .{ "search", "Searched" }, .{ "fetch", "Fetched" }, .{ "delete", "Deleted" },
        .{ "move", "Moved" },      .{ "think", "Thought" },
    };
    for (words) |w| if (std.mem.eql(u8, kind, w[0])) return w[1];
    return "Used";
}

/// What a tool call gave back: its text parts, a diff as its file's path.
fn toolText(s: *cli.Session, u: cli.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (cli.at(u, "content")) |list| if (list == .array) for (list.array.items) |part| {
        const text = if (std.mem.eql(u8, cli.str(part, "type"), "diff")) cli.str(part, "path") else cli.str(part, "content.text");
        if (text.len == 0) continue;
        if (out.items.len > 0) try out.append(s.arena, '\n');
        try out.appendSlice(s.arena, text);
    };
    if (out.items.len == 0) if (cli.at(u, "rawOutput")) |raw| if (raw != .null) {
        return if (raw == .string) raw.string else std.json.Stringify.valueAlloc(s.arena, raw, .{ .whitespace = .indent_2 });
    };
    return out.items;
}
