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
                var buf: [400]u8 = undefined;
                const detail = if (cli.str(block, "input.command").len > 0) cli.str(block, "input.command") else cli.str(block, "input.file_path");
                s.did(std.fmt.bufPrint(&buf, "{s} {s}", .{ cli.str(block, "name"), detail[0..@min(detail.len, 300)] }) catch cli.str(block, "name"));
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
