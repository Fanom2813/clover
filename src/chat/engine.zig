//! One turn of a chat on its own thread: pick a provider, stream the answer,
//! fail over when one gives up, run the tools it asks for, and go again.
const std = @import("std");
const history = @import("../core/history.zig");
const router = @import("../core/router.zig");
const usage = @import("../core/usage.zig");
const net = @import("../core/net.zig");
const sse = @import("../core/sse.zig");
const secrets = @import("../core/secrets.zig");
const registry = @import("../core/registry.zig");
const config = @import("../core/config.zig");
const util = @import("../core/util.zig");
const openai = @import("../providers/openai.zig");
const limits = @import("../providers/limits.zig");
const skills = @import("../skills/skills.zig");
const events = @import("events.zig");
const tools = @import("tools.zig");

pub const Endpoint = struct {
    id: []const u8,
    name: []const u8,
    base_url: []const u8,
    keyless: bool,
};

/// Everything a turn needs, copied so the UI may go on changing its own.
pub const Job = struct {
    endpoints: []const Endpoint,
    candidates: []const router.Candidate,
    round_robin: bool = false,
    system: []const u8 = "",
    messages: []const history.Message,
    mcp: []const config.McpServer = &.{},
    skills: []const skills.Skill = &.{},
    effort: []const u8 = "",
};

pub const Decision = enum(u8) { pending, once, always, deny };

const max_rounds = 12;

pub const Engine = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    router: *router.Router,
    ledger: *usage.Ledger,
    pool: *tools.Pool,
    queue: *events.Queue,
    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    decision: std.atomic.Value(Decision) = .init(.pending),
    decided: std.Io.Event = .unset,
    /// Tools allowed for the rest of this app run.
    allowed: std.ArrayList([]u8) = .empty,
    job_arena: std.heap.ArenaAllocator = undefined,

    pub fn deinit(e: *Engine) void {
        e.stop();
        e.join();
        for (e.allowed.items) |n| e.gpa.free(n);
        e.allowed.deinit(e.gpa);
    }

    pub fn busy(e: *Engine) bool {
        return e.running.load(.acquire);
    }

    pub fn join(e: *Engine) void {
        if (e.thread) |t| t.join();
        e.thread = null;
    }

    pub fn start(e: *Engine, job: Job) !void {
        if (e.busy()) return error.Busy;
        e.join();
        e.job_arena = .init(e.gpa);
        errdefer e.job_arena.deinit();
        const copy = try events.dupe(e.job_arena.allocator(), job);
        e.cancel.store(false, .release);
        e.running.store(true, .release);
        errdefer e.running.store(false, .release);
        e.thread = try std.Thread.spawn(.{}, main, .{ e, copy });
    }

    pub fn stop(e: *Engine) void {
        e.cancel.store(true, .release);
        e.decide(.deny);
    }

    /// Answers the approval the turn is waiting on.
    pub fn decide(e: *Engine, d: Decision) void {
        e.decision.store(d, .release);
        e.decided.set(e.io);
    }

    fn main(e: *Engine, job: Job) void {
        defer e.job_arena.deinit();
        var err_buf: [600]u8 = undefined;
        const err: []const u8 = e.turn(job) catch |x| std.fmt.bufPrint(&err_buf, "{s}", .{describe(x)}) catch "failed";
        e.running.store(false, .release);
        e.queue.push(.{ .done = .{ .err = err } });
    }

    /// Returns "" when the turn ended well, or what to tell the user.
    fn turn(e: *Engine, job: Job) ![]const u8 {
        const a = e.job_arena.allocator();
        var messages: std.ArrayList(history.Message) = .empty;
        try messages.appendSlice(a, job.messages);

        var set: tools.Set = .{};
        try tools.addSkills(&set, a, job.skills);
        for (job.mcp) |server| e.pool.addTools(&set, a, server) catch |x|
            e.notice("MCP server {s}: {s}", .{ server.name, describe(x) });

        var round: usize = 0;
        while (round < max_rounds) : (round += 1) {
            if (e.cancel.load(.acquire)) return "";
            const outcome = try e.generate(a, job, messages.items, set.tools.items);
            switch (outcome) {
                .failed => |why| return why,
                .answered => |m| {
                    try messages.append(a, m);
                    e.queue.push(.{ .message = m });
                    if (m.calls.len == 0 or m.failed) return "";
                    for (m.calls) |c| {
                        const result = try e.runTool(a, job, &set, c);
                        const reply: history.Message = .{ .role = .tool, .call_id = c.id, .name = c.name, .content = result.text, .failed = false, .time = util.nowSec(e.io) };
                        try messages.append(a, reply);
                        e.queue.push(.{ .message = reply });
                    }
                },
            }
        }
        return "Stopped after too many rounds of tool calls.";
    }

    fn notice(e: *Engine, comptime fmt: []const u8, args: anytype) void {
        var buf: [600]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.print(fmt, args) catch {};
        e.queue.push(.{ .notice = w.buffered() });
    }

    const Outcome = union(enum) { answered: history.Message, failed: []const u8 };

    fn generate(e: *Engine, a: std.mem.Allocator, job: Job, messages: []const history.Message, offered: []const openai.Tool) !Outcome {
        if (job.candidates.len == 0) return .{ .failed = "No provider is connected. Open Providers and add a key, or connect a keyless one." };
        const quotas = try a.alloc(?usage.Quota, job.candidates.len);
        for (job.candidates, quotas) |c, *q| q.* = e.ledger.quota(c.provider);
        const now = util.nowSec(e.io);
        const order = try e.router.order(a, job.candidates, quotas, job.round_robin, now);
        if (order.len == 0) {
            if (e.router.soonest(job.candidates, quotas, now)) |wait|
                return .{ .failed = try std.fmt.allocPrint(a, "Every connected provider is resting after errors or limits. The next is ready in {d} s.{s}", .{ @max(wait, 1), e.reasons(a, job) }) };
            return .{ .failed = try std.fmt.allocPrint(a, "Every connected provider refused its key.{s}", .{e.reasons(a, job)}) };
        }
        var last: []const u8 = "";
        for (order) |c| {
            if (e.cancel.load(.acquire)) return error.Cancelled;
            const endpoint = for (job.endpoints) |x| {
                if (std.mem.eql(u8, x.id, c.provider)) break x;
            } else continue;
            // An earlier candidate may have rested or blocked this provider.
            const h = e.router.status(c.provider);
            if (h.blocked or h.until > util.nowSec(e.io)) continue;
            switch (try e.attempt(a, job, endpoint, c, messages, offered)) {
                .answered => |m| return .{ .answered = m },
                .failed => |why| {
                    last = try std.fmt.allocPrint(a, "{s} ({s}): {s}", .{ endpoint.name, c.model, why });
                    e.notice("{s}", .{last});
                },
            }
        }
        return .{ .failed = try std.fmt.allocPrint(a, "No provider could answer. Last error — {s}", .{last}) };
    }

    fn reasons(e: *Engine, a: std.mem.Allocator, job: Job) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        var seen: []const u8 = "";
        for (job.candidates) |c| {
            if (std.mem.eql(u8, seen, c.provider)) continue;
            seen = c.provider;
            const h = e.router.status(c.provider);
            if (h.why().len > 0) out.print(a, "\n{s}: {s}", .{ c.provider, h.why() }) catch break;
        }
        return out.items;
    }

    const Stream = struct {
        e: *Engine,
        answer: openai.Answer,
        parser: sse.Parser = .{},
        seen: limits.Seen,
        /// An error response's body, or an answer that was not a stream.
        raw: std.ArrayList(u8) = .empty,
        event_stream: bool = false,
        problem: ?anyerror = null,
        status: u16 = 0,

        fn header(p: *anyopaque, name: []const u8, value: []const u8) void {
            const s: *Stream = @ptrCast(@alignCast(p));
            if (std.ascii.eqlIgnoreCase(name, "content-type")) s.event_stream = std.ascii.findIgnoreCase(value, "event-stream") != null;
            s.seen.header(name, value);
        }

        fn data(p: *anyopaque, status: u16, bytes: []const u8) bool {
            const s: *Stream = @ptrCast(@alignCast(p));
            s.status = status;
            const gpa = s.e.gpa;
            if (status >= 300 or !s.event_stream) {
                if (s.raw.items.len + bytes.len > 4 << 20) return false;
                s.raw.appendSlice(gpa, bytes) catch return false;
                return true;
            }
            s.parser.feed(gpa, bytes, s, event) catch |x| {
                s.problem = x;
                return false;
            };
            return true;
        }

        fn event(s: *Stream, text: []const u8) anyerror!void {
            const piece = try s.answer.event(text);
            if (piece.reasoning.len > 0) s.e.queue.push(.{ .reasoning = piece.reasoning });
            if (piece.content.len > 0) s.e.queue.push(.{ .content = piece.content });
        }
    };

    fn attempt(e: *Engine, a: std.mem.Allocator, job: Job, endpoint: Endpoint, c: router.Candidate, messages: []const history.Message, offered: []const openai.Tool) !Outcome {
        var key: ?[]u8 = null;
        defer if (key) |k| secrets.wipe(a, k);
        var account_buf: [128]u8 = undefined;
        key = secrets.get(a, registry.secretAccount(&account_buf, endpoint.id)) catch |x| blk: {
            if (!endpoint.keyless) return .{ .failed = secrets.explain(x) };
            break :blk null;
        };
        if (key == null and !endpoint.keyless) {
            try e.router.failed(c, .auth, "No API key saved.", util.nowSec(e.io));
            return .{ .failed = "no API key saved" };
        }

        var headers: std.ArrayList(net.Header) = .empty;
        try headers.append(a, .{ .name = "Content-Type", .value = "application/json" });
        try headers.append(a, .{ .name = "Accept", .value = "text/event-stream" });
        var bearer: []u8 = &.{};
        defer std.crypto.secureZero(u8, bearer);
        if (key) |k| {
            bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{k});
            try headers.append(a, .{ .name = "Authorization", .value = bearer });
        }
        const url = try std.fmt.allocPrint(a, "{s}/chat/completions", .{endpoint.base_url});

        var want_usage = true;
        var with_tools = offered.len > 0;
        var effort = job.effort;
        e.queue.push(.{ .started = .{ .provider = endpoint.name, .model = c.model } });
        while (true) {
            var s: Stream = .{
                .e = e,
                .answer = .init(e.gpa),
                .seen = .{ .now = util.nowSec(e.io), .quota = .{ .provider = c.provider, .seen = util.nowSec(e.io) } },
            };
            defer {
                s.answer.deinit();
                s.parser.deinit(e.gpa);
                s.raw.deinit(e.gpa);
            }
            const body = try openai.body(e.gpa, .{ .model = c.model, .system = job.system, .messages = messages, .tools = if (with_tools) offered else &.{}, .usage = want_usage, .effort = effort });
            defer e.gpa.free(body);
            const result = net.stream(e.gpa, .{ .method = "POST", .url = url, .headers = headers.items, .body = body, .cancel = &e.cancel }, .{ .ctx = &s, .header = Stream.header, .data = Stream.data });
            if (s.seen.any) e.ledger.setQuota(s.seen.quota) catch {};

            var failure: ?struct { kind: router.Failure, why: []const u8 } = null;
            if (result) |status| {
                if (status >= 300) {
                    const why = redact(a, openai.errorMessage(a, s.raw.items), key);
                    // Some servers refuse fields others require: try without.
                    if (status == 400 or status == 422) {
                        if (want_usage and std.mem.indexOf(u8, why, "stream_options") != null) {
                            want_usage = false;
                            continue;
                        }
                        if (effort.len > 0 and std.ascii.findIgnoreCase(why, "reasoning") != null) {
                            effort = "";
                            e.notice("{s} does not take a reasoning effort for {s}; answering without it.", .{ endpoint.name, c.model });
                            continue;
                        }
                        if (with_tools and std.ascii.findIgnoreCase(why, "tool") != null) {
                            with_tools = false;
                            e.notice("{s} does not accept tools for {s}; answering without them.", .{ endpoint.name, c.model });
                            continue;
                        }
                    }
                    failure = .{ .kind = router.classify(status, s.seen.retry_after, why), .why = try std.fmt.allocPrint(a, "HTTP {d}: {s}", .{ status, why }) };
                } else if (s.problem) |x| {
                    failure = .{ .kind = .transient, .why = if (x == error.ProviderError) redact(a, s.answer.err, key) else describe(x) };
                } else {
                    // A server that ignored `stream` answers in one piece.
                    if (!s.event_stream and s.raw.items.len > 0) _ = Stream.event(&s, s.raw.items) catch {};
                    if (s.answer.empty()) failure = .{ .kind = .transient, .why = "the answer was empty" };
                }
            } else |x| switch (x) {
                error.Cancelled => {},
                else => failure = .{ .kind = .transient, .why = describe(x) },
            }

            const cancelled = e.cancel.load(.acquire);
            // A stream that ended without its finish was cut off.
            if (failure == null and !cancelled and s.event_stream and !s.answer.finished)
                failure = .{ .kind = .transient, .why = "the connection closed before the answer ended" };

            const produced = !s.answer.empty();
            const reported = s.answer.tokens_in != null and s.answer.tokens_out != null;
            const out_bytes = s.answer.content.items.len + s.answer.reasoning.items.len;
            const tokens_in = s.answer.tokens_in orelse util.estimateTokens(body.len);
            const tokens_out = s.answer.tokens_out orelse util.estimateTokens(out_bytes);
            e.ledger.record(.{
                .provider = c.provider,
                .model = c.model,
                .failed = failure != null,
                .tokens_in = if (produced or failure == null) tokens_in else 0,
                .tokens_out = if (produced or failure == null) tokens_out else 0,
                .estimated = !reported,
            }) catch {};

            if (failure) |f| {
                if (!cancelled) try e.router.failed(c, f.kind, f.why, util.nowSec(e.io));
                // Nothing shown yet: another provider can answer cleanly.
                if (!produced) return .{ .failed = f.why };
            } else if (!cancelled) e.router.succeeded(c);
            if (cancelled and !produced) return error.Cancelled;
            if (failure) |f| e.notice("{s} stopped partway: {s}", .{ endpoint.name, f.why });

            // A cut-off answer is kept as shown, but its tool calls are not run.
            const partial = failure != null or cancelled;
            const calls = if (partial) &.{} else try s.answer.calls();
            const m: history.Message = .{
                .role = .assistant,
                .content = s.answer.content.items,
                .reasoning = s.answer.reasoning.items,
                .calls = calls,
                .provider = endpoint.name,
                .model = c.model,
                .tokens_in = tokens_in,
                .tokens_out = tokens_out,
                .estimated = !reported,
                .time = util.nowSec(e.io),
            };
            return .{ .answered = try events.dupe(a, m) };
        }
    }

    const ToolResult = struct { text: []const u8 };

    fn approve(e: *Engine, server: []const u8, tool: []const u8, args: []const u8) !bool {
        const a = e.job_arena.allocator();
        // "Allow for this session" is for the same tool on the same server.
        const key = try std.fmt.allocPrint(a, "{s}\x00{s}", .{ server, tool });
        for (e.allowed.items) |k| if (std.mem.eql(u8, k, key)) return true;
        e.decided.reset();
        e.decision.store(.pending, .release);
        if (e.cancel.load(.acquire)) return false;
        e.queue.push(.{ .approval = .{ .server = server, .tool = tool, .args = args } });
        e.decided.waitUncancelable(e.io);
        switch (e.decision.load(.acquire)) {
            .once => return true,
            .always => {
                try e.allowed.append(e.gpa, try e.gpa.dupe(u8, key));
                return true;
            },
            .deny, .pending => return false,
        }
    }

    fn runTool(e: *Engine, a: std.mem.Allocator, job: Job, set: *const tools.Set, c: history.ToolCall) !ToolResult {
        const target = set.find(c.name) orelse return .{ .text = "There is no such tool." };
        if (e.cancel.load(.acquire)) return .{ .text = "Cancelled by the user." };
        const denied: ToolResult = .{ .text = "The user did not allow this tool to run." };
        switch (target) {
            .mcp => |m| {
                if (!try e.approve(m.client.name, m.tool, c.arguments)) return denied;
                e.notice("Running {s} on {s}…", .{ m.tool, m.client.name });
                const r = m.client.call(a, m.tool, c.arguments) catch |x| {
                    const why = try std.fmt.allocPrint(a, "The tool failed: {s} {s}", .{ describe(x), m.client.err });
                    if (x != error.ServerError) e.pool.drop(m.client);
                    return .{ .text = why };
                };
                return .{ .text = if (r.failed) try std.mem.concat(a, u8, &.{ "Error: ", r.text }) else r.text };
            },
            .use_skill, .read_skill_file, .run_skill_script => {
                const Args = struct { name: []const u8, path: []const u8 = "", script: []const u8 = "", args: []const []const u8 = &.{} };
                const args = util.fromJson(Args, a, c.arguments) catch return .{ .text = "The arguments were not understood." };
                const skill = for (job.skills) |s| {
                    if (std.mem.eql(u8, s.name, args.name)) break s;
                } else return .{ .text = "There is no such skill." };
                if (target == .run_skill_script) {
                    if (!try e.approve(skill.name, args.script, c.arguments)) return denied;
                    const r = skills.run(a, e.io, skill, args.script, args.args) catch |x| return .{ .text = try std.fmt.allocPrint(a, "The script could not run: {s}", .{@errorName(x)}) };
                    return .{ .text = try std.fmt.allocPrint(a, "{s}{s}", .{ if (r.failed) "The script failed.\n" else "", r.text }) };
                }
                const text = skills.read(a, e.io, skill, if (target == .use_skill) "" else args.path) catch return .{ .text = "That could not be read." };
                return .{ .text = text };
            },
        }
    }
};

/// A provider that echoes the key in its error must not get it onto the screen
/// or into the conversation file.
fn redact(a: std.mem.Allocator, message: []const u8, key: ?[]const u8) []const u8 {
    const k = key orelse return a.dupe(u8, message) catch "";
    if (k.len < 6) return a.dupe(u8, message) catch "";
    return std.mem.replaceOwned(u8, a, message, k, "[key]") catch "(unreadable error)";
}

pub fn describe(e: anyerror) []const u8 {
    return switch (e) {
        error.Cancelled => "",
        error.Network => "could not reach the server (offline, DNS, TLS, or it stopped responding)",
        error.NoHttpClient => "libcurl is not installed on this system",
        error.BadUrl => "the address is not an https URL (or http to this computer)",
        error.NoCommand => "no command is set",
        error.FileNotFound => "the program was not found",
        error.Closed => "the server stopped",
        error.NoAnswer => "the server did not answer",
        error.Unauthorized => "the server refused the token",
        error.MissingSecret => "a required secret is not saved",
        error.ServerError => "the server returned an error",
        error.ServerRefused => "the server refused the request",
        error.SecretStoreUnavailable => "the system credential store is unavailable",
        error.SecretStoreFailed => "the system credential store refused",
        error.OutOfMemory => "out of memory",
        else => @errorName(e),
    };
}

test "keys are scrubbed from provider errors" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("bad key [key]!", redact(arena.allocator(), "bad key sk-123456!", "sk-123456"));
}
