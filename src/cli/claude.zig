//! Claude Code in print mode with streamed JSON both ways. Permission
//! questions come to us as `can_use_tool` control requests.
const std = @import("std");
const cli = @import("cli.zig");

pub fn argv(a: std.mem.Allocator, env: *std.process.Environ.Map, req: cli.Request, resume_id: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(a, &.{
        req.program,
        "-p",
        // Nothing of the user's setup is started for this: no hooks, MCP
        // servers, skills or allow rules. The sign-in is still used.
        "--disable-slash-commands",
        "--strict-mcp-config",
        "--setting-sources",
        "",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        "--include-partial-messages",
        "--permission-prompt-tool",
        "stdio",
        "--permission-mode",
        // Full access is Clover answering yes, so a change of mode needs no
        // new process.
        permissionMode(req),
    });
    if (resume_id.len > 0) try list.appendSlice(a, &.{ "--resume", resume_id });
    // Project instructions and memory files of its own stay out too.
    try env.put("CLAUDE_CODE_DISABLE_CLAUDE_MDS", "1");
    try env.put("CLAUDE_CODE_DISABLE_AUTO_MEMORY", "1");
    // Only the tools for the work: every other one is sent with every request.
    try list.appendSlice(a, &.{ "--tools", if (req.project) "Bash,Read,Edit,Write,Glob,Grep,WebFetch,WebSearch" else "" });
    // `--safe-mode` also refuses servers named here, so it is only for none.
    if (req.mcp.len == 0) try list.append(a, "--safe-mode") else try list.appendSlice(a, &.{ "--mcp-config", try mcpConfig(a, env, req.mcp) });
    if (req.chosenModel().len > 0) try list.appendSlice(a, &.{ "--model", req.chosenModel() });
    if (req.effort.len > 0) try list.appendSlice(a, &.{ "--effort", req.effort });
    if (req.system.len > 0) try list.appendSlice(a, &.{ "--append-system-prompt", req.system });
    return list.items;
}

fn permissionMode(req: cli.Request) []const u8 {
    return if (req.project and req.mode == .accept_edits) "acceptEdits" else "default";
}

/// Clover's servers as `--mcp-config` takes them. A secret is named, not
/// written: its value is in the process's environment.
fn mcpConfig(a: std.mem.Allocator, env: *std.process.Environ.Map, servers: []const cli.Mcp) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var w: std.json.Stringify = .{ .writer = &out.writer };
    try w.beginObject();
    try w.objectField("mcpServers");
    try w.beginObject();
    for (servers, 0..) |m, i| {
        try w.objectField(m.name);
        try w.beginObject();
        if (m.http) {
            try w.objectField("type");
            try w.write("http");
            try w.objectField("url");
            try w.write(m.url);
            if (m.token.len > 0) {
                const variable = try std.fmt.allocPrint(a, "CLOVER_MCP_TOKEN_{d}", .{i});
                try env.put(variable, m.token);
                try w.objectField("headers");
                try w.write(.{ .Authorization = try std.fmt.allocPrint(a, "Bearer ${{{s}}}", .{variable}) });
            }
        } else if (m.command.len > 0) {
            try w.objectField("command");
            try w.write(m.command[0]);
            try w.objectField("args");
            try w.write(m.command[1..]);
            try w.objectField("env");
            try w.beginObject();
            for (m.env) |v| {
                try env.put(v.name, v.value);
                try w.objectField(v.name);
                try w.write(try std.fmt.allocPrint(a, "${{{s}}}", .{v.name}));
            }
            try w.endObject();
        }
        try w.endObject();
    }
    try w.endObject();
    try w.endObject();
    return out.written();
}

/// Applies a changed model or mode to the running process.
pub fn settle(s: *cli.Session) !void {
    const model = s.req.chosenModel();
    if (!std.mem.eql(u8, model, s.model_buf[0..s.model_len])) {
        try s.send(.{ .type = "control_request", .request_id = "model", .request = .{ .subtype = "set_model", .model = if (model.len > 0) model else null } });
        cli.setModel(s, model);
    }
    if (s.req.mode != s.mode) {
        try s.send(.{ .type = "control_request", .request_id = "mode", .request = .{ .subtype = "set_permission_mode", .mode = permissionMode(s.req) } });
        s.mode = s.req.mode;
    }
}

const Step = struct { verb: []const u8, what: []const u8 };

/// A tool call of Claude Code's, as the work log says it.
fn step(s: *cli.Session, block: cli.Value) Step {
    const name = cli.str(block, "name");
    const known = [_]struct { name: []const u8, verb: []const u8, key: []const u8 }{
        .{ .name = "Bash", .verb = "Ran", .key = "input.command" },
        .{ .name = "Read", .verb = "Read", .key = "input.file_path" },
        .{ .name = "Edit", .verb = "Edited", .key = "input.file_path" },
        .{ .name = "MultiEdit", .verb = "Edited", .key = "input.file_path" },
        .{ .name = "Write", .verb = "Wrote", .key = "input.file_path" },
        .{ .name = "NotebookEdit", .verb = "Edited", .key = "input.notebook_path" },
        .{ .name = "Grep", .verb = "Searched", .key = "input.pattern" },
        .{ .name = "Glob", .verb = "Listed", .key = "input.pattern" },
        .{ .name = "WebFetch", .verb = "Fetched", .key = "input.url" },
        .{ .name = "WebSearch", .verb = "Searched the web", .key = "input.query" },
        .{ .name = "Task", .verb = "Delegated", .key = "input.description" },
        .{ .name = "TodoWrite", .verb = "Planned", .key = "" },
    };
    for (known) |k| if (std.mem.eql(u8, name, k.name)) return .{ .verb = k.verb, .what = if (k.key.len > 0) cli.str(block, k.key) else "" };
    const input = if (cli.at(block, "input")) |v| std.json.Stringify.valueAlloc(s.arena, v, .{}) catch "" else "";
    return .{ .verb = name, .what = input };
}

/// A tool result's content: text, or a list of parts of which the text ones count.
fn resultText(s: *cli.Session, content: ?cli.Value) ![]const u8 {
    const v = content orelse return "";
    if (v == .string) return v.string;
    if (v != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (v.array.items) |part| {
        const text = cli.str(part, "text");
        if (text.len == 0) continue;
        if (out.items.len > 0) try out.append(s.arena, '\n');
        try out.appendSlice(s.arena, text);
    }
    return out.items;
}

pub fn turn(s: *cli.Session) !void {
    try s.send(.{ .type = "user", .message = .{ .role = "user", .content = s.req.prompt } });
    while (try s.next()) |m| {
        const kind = cli.str(m, "type");
        s.setId(cli.str(m, "session_id"));
        if (std.mem.eql(u8, kind, "stream_event")) {
            const event = cli.str(m, "event.type");
            if (std.mem.eql(u8, event, "content_block_start") and std.mem.eql(u8, cli.str(m, "event.content_block.type"), "text")) try s.paragraph();
            if (std.mem.eql(u8, event, "content_block_delta")) {
                try s.say(cli.str(m, "event.delta.text"));
                try s.think(cli.str(m, "event.delta.thinking"));
            }
        } else if (std.mem.eql(u8, kind, "assistant")) {
            const content = cli.at(m, "message.content") orelse continue;
            if (content != .array) continue;
            for (content.array.items) |block| {
                if (!std.mem.eql(u8, cli.str(block, "type"), "tool_use")) continue;
                const st = step(s, block);
                try s.begin(cli.str(block, "id"), st.verb, st.what);
            }
        } else if (std.mem.eql(u8, kind, "user")) {
            // What its tools gave back comes as the user's turn.
            const content = cli.at(m, "message.content") orelse continue;
            if (content != .array) continue;
            for (content.array.items) |block| {
                if (!std.mem.eql(u8, cli.str(block, "type"), "tool_result")) continue;
                const failed = if (cli.at(block, "is_error")) |v| v == .bool and v.bool else false;
                try s.end(cli.str(block, "tool_use_id"), "Used", "a tool", try resultText(s, cli.at(block, "content")), failed);
            }
        } else if (std.mem.eql(u8, kind, "control_request")) {
            try control(s, m);
        } else if (std.mem.eql(u8, kind, "rate_limit_event")) {
            var plan = s.answer.plan orelse @import("../core/usage.zig").Plan{};
            if (cli.float(m, "rate_limit_info.unifiedWindows.five_hour.utilization")) |u| {
                plan.session_used = percent(u * 100);
                plan.session_reset = cli.int(m, "rate_limit_info.unifiedWindows.five_hour.resetsAt") orelse 0;
            }
            if (cli.float(m, "rate_limit_info.unifiedWindows.seven_day.utilization")) |u| {
                plan.week_used = percent(u * 100);
                plan.week_reset = cli.int(m, "rate_limit_info.unifiedWindows.seven_day.resetsAt") orelse 0;
            }
            s.answer.plan = plan;
        } else if (std.mem.eql(u8, kind, "result")) {
            const usage = [_][]const u8{ "usage.input_tokens", "usage.cache_creation_input_tokens", "usage.cache_read_input_tokens" };
            var in: i64 = 0;
            for (usage) |path| in += cli.int(m, path) orelse 0;
            if (in > 0) s.answer.tokens_in = @intCast(in);
            if (cli.int(m, "usage.output_tokens")) |n| if (n > 0) {
                s.answer.tokens_out = @intCast(n);
            };
            const failed = if (cli.at(m, "is_error")) |v| v == .bool and v.bool else false;
            if (failed) {
                const why = cli.str(m, "result");
                const errors = cli.at(m, "errors") orelse cli.Value{ .null = {} };
                const listed = if (errors == .array and errors.array.items.len > 0 and errors.array.items[0] == .string) errors.array.items[0].string else cli.str(m, "subtype");
                try s.fail(if (why.len > 0) why else listed);
            } else if (s.answer.content.items.len == 0) try s.say(cli.str(m, "result"));
            s.answer.finished = true;
            return;
        }
    }
}

pub fn percent(v: f64) i16 {
    return @intFromFloat(std.math.clamp(@round(v), 0, 100));
}

fn control(s: *cli.Session, m: cli.Value) !void {
    const id = cli.str(m, "request_id");
    if (!std.mem.eql(u8, cli.str(m, "request.subtype"), "can_use_tool")) {
        return s.send(.{ .type = "control_response", .response = .{ .subtype = "error", .request_id = id, .@"error" = "unsupported" } });
    }
    const input = cli.at(m, "request.input") orelse cli.Value{ .null = {} };
    const shown = try std.json.Stringify.valueAlloc(s.line.allocator(), input, .{});
    const command = cli.str(m, "request.input.command");
    const tool = cli.str(m, "request.tool_name");
    if (s.allow(tool, if (command.len > 0) command else shown, std.mem.startsWith(u8, tool, "mcp__"))) {
        try s.send(.{ .type = "control_response", .response = .{ .subtype = "success", .request_id = id, .response = .{ .behavior = "allow", .updatedInput = input } } });
    } else {
        try s.send(.{ .type = "control_response", .response = .{ .subtype = "success", .request_id = id, .response = .{ .behavior = "deny", .message = "The user did not allow this." } } });
    }
}
