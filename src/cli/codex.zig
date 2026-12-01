//! `codex app-server`: JSON-RPC without the version field. One thread, one
//! turn; it asks us before running or changing what its sandbox forbids.
const std = @import("std");
const cli = @import("cli.zig");
const usage = @import("../core/usage.zig");
const percent = @import("claude.zig").percent;

pub fn hello(s: *cli.Session) !void {
    _ = try call(s, "initialize", .{ .clientInfo = .{ .name = "clover", .version = "1" } });
    try s.send(.{ .method = "initialized" });
}

const Policy = struct { sandbox: []const u8, approval: []const u8, kind: []const u8 };

fn policyOf(req: cli.Request) Policy {
    // Without a project it only reads; asking is left on for MCP tools.
    if (!req.project) return .{ .sandbox = "read-only", .approval = if (req.mcp.len > 0) "untrusted" else "never", .kind = "readOnly" };
    return switch (req.mode) {
        .supervised => .{ .sandbox = "read-only", .approval = "untrusted", .kind = "readOnly" },
        .accept_edits => .{ .sandbox = "workspace-write", .approval = "on-request", .kind = "workspaceWrite" },
        .full_access => .{ .sandbox = "danger-full-access", .approval = "never", .kind = "dangerFullAccess" },
    };
}

/// A new thread or an old one, in this process; the one in hand is let go.
/// Codex saves threads, so one can be taken up again later.
pub fn conversation(s: *cli.Session, resume_id: []const u8) !void {
    if (s.id_len > 0 and !std.mem.eql(u8, s.id(), resume_id)) _ = call(s, "thread/unsubscribe", .{ .threadId = s.id() }) catch {};
    s.answer.problem = "";
    const policy = policyOf(s.req);
    const model: ?[]const u8 = if (s.req.chosenModel().len > 0) s.req.chosenModel() else null;
    const system: ?[]const u8 = if (s.req.system.len > 0) s.req.system else null;
    const thread = if (resume_id.len == 0)
        try call(s, "thread/start", .{ .cwd = s.req.cwd, .sandbox = policy.sandbox, .approvalPolicy = policy.approval, .model = model, .developerInstructions = system })
    else
        call(s, "thread/resume", .{ .threadId = resume_id, .cwd = s.req.cwd, .sandbox = policy.sandbox, .approvalPolicy = policy.approval, .model = model, .developerInstructions = system, .excludeTurns = true }) catch return error.NotResumed;
    s.setId(cli.str(thread, "result.thread.id"));
}

/// A request and its answer, passing over what else arrives meanwhile.
fn call(s: *cli.Session, method: []const u8, params: anytype) !cli.Value {
    s.request += 1;
    try s.send(.{ .id = s.request, .method = method, .params = params });
    while (try s.next()) |m| {
        if (cli.str(m, "method").len > 0 or cli.int(m, "id") != s.request) continue;
        if (cli.at(m, "error") != null) {
            try s.fail(cli.str(m, "error.message"));
            return error.Refused;
        }
        return m;
    }
    return error.Closed;
}

const Empty = struct {};

pub fn turn(s: *cli.Session) !void {
    s.request += 1;
    const asked = s.request;
    const policy = policyOf(s.req);
    // Said every turn, so a change of model or mode needs no new process.
    try s.send(.{ .id = asked, .method = "turn/start", .params = .{
        .cwd = s.req.cwd,
        .approvalPolicy = policy.approval,
        .sandboxPolicy = .{ .type = policy.kind },
        .model = if (s.req.chosenModel().len > 0) s.req.chosenModel() else null,
        .threadId = s.id(),
        .input = .{.{ .type = "text", .text = s.req.prompt }},
        .effort = if (s.req.effort.len > 0) s.req.effort else null,
    } });
    // What the last file change would touch, for the question about it.
    var changing: []const u8 = "";
    // The reasoning item in hand streamed some text.
    var thought = false;
    while (try s.next()) |m| {
        const method = cli.str(m, "method");
        const id = cli.at(m, "id");
        if (method.len == 0) {
            if (cli.int(m, "id") == asked and cli.at(m, "error") != null) return s.fail(cli.str(m, "error.message"));
        } else if (id) |request| {
            const command = std.mem.eql(u8, method, "item/commandExecution/requestApproval");
            if (command or std.mem.eql(u8, method, "item/fileChange/requestApproval")) {
                const detail = if (command) cli.str(m, "params.command") else if (changing.len > 0) changing else cli.str(m, "params.reason");
                const yes = s.allow(if (command) "a command" else "a file change", detail, false);
                try s.send(.{ .id = request, .result = .{ .decision = if (yes) "accept" else "decline" } });
            } else if (std.mem.eql(u8, method, "mcpServer/elicitation/request")) {
                const yes = s.allow("an MCP tool", cli.str(m, "params.message"), true);
                try s.send(.{ .id = request, .result = .{ .action = if (yes) "accept" else "decline", .content = if (yes) Empty{} else null } });
            } else try s.send(.{ .id = request, .@"error" = .{ .code = -32601, .message = "unsupported" } });
        } else if (std.mem.eql(u8, method, "turn/started")) {
            const turn_id = cli.str(m, "params.turn.id");
            if (turn_id.len <= s.turn_buf.len) {
                @memcpy(s.turn_buf[0..turn_id.len], turn_id);
                s.turn_len.store(@intCast(turn_id.len), .release);
            }
        } else if (std.mem.eql(u8, method, "item/agentMessage/delta")) {
            try s.say(cli.str(m, "params.delta"));
        } else if (std.mem.eql(u8, method, "item/reasoning/summaryTextDelta") or std.mem.eql(u8, method, "item/reasoning/textDelta")) {
            // Summaries when the model gives them, its raw text otherwise;
            // an item that streamed neither is read whole when it ends.
            try s.think(cli.str(m, "params.delta"));
            thought = true;
        } else if (std.mem.eql(u8, method, "item/reasoning/summaryPartAdded")) {
            if (s.answer.reasoning.items.len > 0) try s.think("\n\n");
        } else if (std.mem.eql(u8, method, "item/started")) {
            const item = cli.at(m, "params.item") orelse continue;
            const kind = cli.str(item, "type");
            if (std.mem.eql(u8, kind, "agentMessage")) try s.paragraph();
            if (std.mem.eql(u8, kind, "reasoning")) {
                if (s.answer.reasoning.items.len > 0) try s.think("\n\n");
                thought = false;
            }
            if (std.mem.eql(u8, kind, "fileChange")) changing = try paths(s, item);
            if (step(s, item)) |st| try s.begin(cli.str(item, "id"), st.verb, st.what);
        } else if (std.mem.eql(u8, method, "item/completed")) {
            const item = cli.at(m, "params.item") orelse continue;
            const kind = cli.str(item, "type");
            if (std.mem.eql(u8, kind, "reasoning") and !thought) {
                for ([_][]const u8{ "summary", "content" }) |field| if (cli.at(item, field)) |parts| if (parts == .array) {
                    for (parts.array.items) |part| if (part == .string) try s.think(part.string);
                    if (parts.array.items.len > 0) break;
                };
            }
            if (step(s, item)) |st| {
                const status = cli.str(item, "status");
                const bad_status = std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "declined");
                const exit = cli.int(item, "exitCode");
                const failed = bad_status or (exit != null and exit.? != 0) or cli.at(item, "error") != null and cli.at(item, "error").? != .null;
                try s.end(cli.str(item, "id"), st.verb, st.what, try output(s, item, kind), failed);
            }
        } else if (std.mem.eql(u8, method, "thread/tokenUsage/updated")) {
            // `total` counts the whole thread; `last` is one model call.
            if (cli.int(m, "params.tokenUsage.last.inputTokens")) |n| s.answer.tokens_in = (s.answer.tokens_in orelse 0) + @as(u64, @intCast(@max(n, 0)));
            if (cli.int(m, "params.tokenUsage.last.outputTokens")) |n| s.answer.tokens_out = (s.answer.tokens_out orelse 0) + @as(u64, @intCast(@max(n, 0)));
        } else if (std.mem.eql(u8, method, "account/rateLimits/updated")) {
            var plan: usage.Plan = .{};
            window(m, "params.rateLimits.primary", &plan);
            window(m, "params.rateLimits.secondary", &plan);
            s.answer.plan = plan;
        } else if (std.mem.eql(u8, method, "error")) {
            const retrying = if (cli.at(m, "params.willRetry")) |v| v == .bool and v.bool else false;
            if (!retrying) try s.fail(cli.str(m, "params.error.message"));
        } else if (std.mem.eql(u8, method, "turn/completed")) {
            if (std.mem.eql(u8, cli.str(m, "params.turn.status"), "failed")) {
                const why = cli.str(m, "params.turn.error.message");
                if (why.len > 0) try s.fail(why) else if (s.answer.problem.len == 0) try s.fail("the turn failed");
            } else s.answer.problem = "";
            s.answer.finished = true;
            return;
        }
    }
}

const Step = struct { verb: []const u8, what: []const u8 };

/// What an item does, for the work log; null for what is not a tool.
fn step(s: *cli.Session, item: cli.Value) ?Step {
    const kind = cli.str(item, "type");
    if (std.mem.eql(u8, kind, "commandExecution")) return .{ .verb = "Ran", .what = cli.str(item, "command") };
    if (std.mem.eql(u8, kind, "fileChange")) return .{ .verb = "Edited", .what = paths(s, item) catch "" };
    if (std.mem.eql(u8, kind, "mcpToolCall")) return .{ .verb = "Called", .what = std.fmt.allocPrint(s.arena, "{s} · {s}", .{ cli.str(item, "server"), cli.str(item, "tool") }) catch cli.str(item, "tool") };
    if (std.mem.eql(u8, kind, "dynamicToolCall")) return .{ .verb = "Called", .what = cli.str(item, "tool") };
    if (std.mem.eql(u8, kind, "webSearch")) return .{ .verb = "Searched", .what = cli.str(item, "query") };
    if (std.mem.eql(u8, kind, "imageView")) return .{ .verb = "Viewed", .what = cli.str(item, "path") };
    return null;
}

/// The files a change touches, one a line.
fn paths(s: *cli.Session, item: cli.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (cli.at(item, "changes")) |list| if (list == .array) for (list.array.items) |c| {
        try out.print(s.arena, "{s}{s}", .{ if (out.items.len > 0) "\n" else "", cli.str(c, "path") });
    };
    return out.items;
}

/// What a finished item gave back, as text.
fn output(s: *cli.Session, item: cli.Value, kind: []const u8) ![]const u8 {
    if (std.mem.eql(u8, kind, "commandExecution")) {
        const text = cli.str(item, "aggregatedOutput");
        const exit = cli.int(item, "exitCode");
        return if (exit != null and exit.? != 0) std.fmt.allocPrint(s.arena, "{s}{s}exit code {d}", .{ text, if (text.len > 0 and text[text.len - 1] != '\n') "\n" else "", exit.? }) else text;
    }
    if (std.mem.eql(u8, kind, "fileChange")) {
        var out: std.ArrayList(u8) = .empty;
        if (cli.at(item, "changes")) |list| if (list == .array) for (list.array.items) |c| {
            try out.print(s.arena, "{s}{s}\n{s}", .{ if (out.items.len > 0) "\n\n" else "", cli.str(c, "path"), cli.str(c, "diff") });
        };
        return out.items;
    }
    for ([_][]const u8{ "error", "result", "contentItems", "results" }) |field| if (cli.at(item, field)) |v| if (v != .null) {
        if (v == .string) return v.string;
        if (v == .object) if (v.object.get("message")) |msg| if (msg == .string) return msg.string;
        return std.json.Stringify.valueAlloc(s.arena, v, .{ .whitespace = .indent_2 });
    };
    return "";
}

/// A window of up to a day is the session's; a longer one the week's.
fn window(m: cli.Value, path: []const u8, plan: *usage.Plan) void {
    const w = cli.at(m, path) orelse return;
    const used = cli.float(w, "usedPercent") orelse return;
    const reset = cli.int(w, "resetsAt") orelse 0;
    if ((cli.int(w, "windowDurationMins") orelse 0) <= 24 * 60) {
        plan.session_used = percent(used);
        plan.session_reset = reset;
    } else {
        plan.week_used = percent(used);
        plan.week_reset = reset;
    }
}
