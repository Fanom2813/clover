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
const coding = @import("../agent/coding.zig");
const catalog = @import("../catalog/catalog.zig");
const cli = @import("../cli/cli.zig");
const Keeper = @import("../cli/keeper.zig").Keeper;
const edits = @import("../agent/edits.zig");
const Shells = @import("../agent/shells.zig").Shells;

pub const Endpoint = struct {
    id: []const u8,
    name: []const u8,
    base_url: []const u8,
    keyless: bool,
    /// An installed agent instead of a web API, and where its program is.
    cli: catalog.Cli = .none,
    program: []const u8 = "",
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
    /// Where the coding tools work; empty offers none.
    folder: []const u8 = "",
    mode: config.Mode = .supervised,
    /// For installed agents, which have their own tools: the instructions
    /// without those about Clover's, and an empty directory to work in when
    /// there is no project.
    agent_system: []const u8 = "",
    /// The chat's id, under which agents' sessions are remembered.
    chat: []const u8 = "",
    scratch: []const u8 = "",
};

pub const Decision = enum(u8) { pending, once, always, deny };

const max_rounds = 50;
/// How often a request nothing could answer is tried again, and the longest
/// wait worth sitting through; a longer one is left to the user.
const max_retries = 4;
const max_wait_s = 60;

pub const Engine = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    router: *router.Router,
    ledger: *usage.Ledger,
    pool: *tools.Pool,
    queue: *events.Queue,
    shells: ?*Shells = null,
    /// Runs the installed agents.
    agents: ?*Keeper = null,
    /// The user asked for the command being waited on to carry on alone.
    to_background: std.atomic.Value(bool) = .init(false),
    /// The command the turn is waiting on, or 0.
    waiting_on: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,
    /// The first wait before trying again; it doubles each time.
    retry_base_ms: u32 = 2000,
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
        if (job.folder.len > 0 and e.shells != null) try tools.addCoding(&set, a);
        try tools.addSkills(&set, a, job.skills);
        for (job.mcp) |server| e.pool.addTools(&set, a, server) catch |x|
            e.notice("MCP server {s}: {s}", .{ server.name, describe(x) });

        var round: usize = 0;
        while (round < max_rounds) : (round += 1) {
            if (e.cancel.load(.acquire)) return "";
            const outcome = try e.generate(a, job, messages.items, set.tools.items);
            switch (outcome) {
                .failed => |f| return f.why,
                .answered => |m| {
                    try messages.append(a, m);
                    e.queue.push(.{ .message = m });
                    if (m.calls.len == 0 or m.failed) return "";
                    for (m.calls) |c| {
                        const result = try e.runTool(a, job, &set, c);
                        const reply: history.Message = .{ .role = .tool, .call_id = c.id, .name = c.name, .content = result.text, .is_error = result.failed, .time = util.nowSec(e.io) };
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

    const Failed = struct { why: []const u8, kind: router.Failure = .request };
    const Outcome = union(enum) { answered: history.Message, failed: Failed };

    /// How long the provider asked for, if another try could succeed; null
    /// if it would only fail the same way.
    fn retryable(kind: router.Failure) ?i64 {
        const after: i64 = switch (kind) {
            .rate_limited, .upstream_limited => |after| after orelse 0,
            .transient => 0,
            .auth, .exhausted, .model, .request => return null,
        };
        return if (after > max_wait_s) null else after;
    }

    /// Waits, unless the user stops the turn first.
    fn pause(e: *Engine, ms: u64) !void {
        var left = ms;
        while (!e.cancel.load(.acquire)) {
            if (left == 0) return;
            const step = @min(left, 50);
            try std.Io.sleep(e.io, .fromMilliseconds(@intCast(step)), .awake);
            left -= step;
        }
        return error.Cancelled;
    }

    fn generate(e: *Engine, a: std.mem.Allocator, job: Job, messages: []const history.Message, offered: []const openai.Tool) !Outcome {
        if (job.candidates.len == 0) return .{ .failed = .{ .why = "No provider is connected. Open Providers and add a key, or connect a keyless one. A connected one with no models yet needs Discover." } };
        const quotas = try a.alloc(?usage.Quota, job.candidates.len);
        for (job.candidates, quotas) |c, *q| q.* = e.ledger.quota(c.provider);
        var now = util.nowSec(e.io);
        var order = try e.router.order(a, job.candidates, quotas, job.round_robin, now);
        // All resting, but one is ready soon: wait for it.
        if (order.len == 0) if (e.router.soonest(job.candidates, quotas, now)) |wait| if (wait <= max_wait_s) {
            e.notice("Every provider is resting. Trying again in {d} s…", .{@max(wait, 1)});
            try e.pause(@intCast(@max(wait, 1) * 1000));
            e.notice("", .{});
            now = util.nowSec(e.io);
            order = try e.router.order(a, job.candidates, quotas, job.round_robin, now);
        };
        if (order.len == 0) {
            if (e.router.soonest(job.candidates, quotas, now)) |wait|
                return .{ .failed = .{ .why = try std.fmt.allocPrint(a, "Every connected provider is resting after errors or limits. The next is ready in {d} s.{s}", .{ @max(wait, 1), e.reasons(a, job) }) } };
            return .{ .failed = .{ .why = try std.fmt.allocPrint(a, "Every connected provider refused its key.{s}", .{e.reasons(a, job)}) } };
        }

        var last: []const u8 = "";
        var retries: u5 = 0;
        while (true) {
            // Providers that failed as a whole in this pass.
            var down: std.ArrayList([]const u8) = .empty;
            var again: std.ArrayList(router.Candidate) = .empty;
            var asked: ?i64 = null;
            pass: for (order) |c| {
                if (e.cancel.load(.acquire)) return error.Cancelled;
                const endpoint = for (job.endpoints) |x| {
                    if (std.mem.eql(u8, x.id, c.provider)) break x;
                } else continue;
                for (down.items) |id| if (std.mem.eql(u8, id, c.provider)) continue :pass;
                const outcome = if (endpoint.cli == .none)
                    try e.attempt(a, job, endpoint, c, messages, offered, retries == 0)
                else
                    try e.attemptAgent(a, job, endpoint, c, messages, retries == 0);
                switch (outcome) {
                    .answered => |m| return .{ .answered = m },
                    .failed => |f| {
                        last = try std.fmt.allocPrint(a, "{s} ({s}): {s}", .{ endpoint.name, c.model, f.why });
                        e.notice("{s}", .{last});
                        switch (f.kind) {
                            .model, .upstream_limited, .request => {},
                            .auth, .exhausted, .rate_limited, .transient => try down.append(a, c.provider),
                        }
                        if (retryable(f.kind)) |after| {
                            try again.append(a, c);
                            asked = if (asked) |x| @min(x, after) else after;
                        }
                    },
                }
            }
            if (again.items.len == 0 or retries == max_retries) break;
            const ms: u64 = @max(@as(u64, e.retry_base_ms) << @intCast(retries), @as(u64, @intCast(asked.?)) * 1000);
            retries += 1;
            e.notice("{s}\nTrying again in {d} s (retry {d} of {d})…", .{ last, (ms + 999) / 1000, retries, max_retries });
            try e.pause(ms);
            e.notice("Retry {d} of {d}…", .{ retries, max_retries });
            order = again.items;
        }
        const tried: []const u8 = if (retries == 0) "" else try std.fmt.allocPrint(a, " after {d} retries", .{retries});
        return .{ .failed = .{ .why = try std.fmt.allocPrint(a, "No provider could answer{s}. Last error — {s}", .{ tried, last }) } };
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
            if (s.e.queue.failed.load(.acquire)) return error.EventQueueFull;
            const piece = try s.answer.event(text);
            if (piece.reasoning.len > 0) s.e.queue.push(.{ .reasoning = piece.reasoning });
            if (piece.content.len > 0) s.e.queue.push(.{ .content = piece.content });
        }
    };

    fn attempt(e: *Engine, a: std.mem.Allocator, job: Job, endpoint: Endpoint, c: router.Candidate, messages: []const history.Message, offered: []const openai.Tool, first: bool) !Outcome {
        var key: ?[]u8 = null;
        defer if (key) |k| secrets.wipe(a, k);
        var account_buf: [128]u8 = undefined;
        key = secrets.get(a, registry.secretAccount(&account_buf, endpoint.id)) catch |x| blk: {
            if (!endpoint.keyless) return .{ .failed = .{ .why = secrets.explain(x) } };
            break :blk null;
        };
        if (key == null and !endpoint.keyless) {
            try e.router.failed(c, .auth, "No API key saved.", util.nowSec(e.io));
            return .{ .failed = .{ .why = "no API key saved", .kind = .auth } };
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
                    if (!s.event_stream and s.raw.items.len > 0) _ = Stream.event(&s, s.raw.items) catch |x| {
                        failure = .{ .kind = .request, .why = describe(x) };
                    };
                    if (failure == null and s.answer.empty()) failure = .{ .kind = .transient, .why = "the answer was empty" };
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
                // Retries of one turn do not lengthen the rest each time.
                if (!cancelled and first) try e.router.failed(c, f.kind, f.why, util.nowSec(e.io));
                // Nothing shown yet: another provider can answer cleanly.
                if (!produced) return .{ .failed = .{ .why = f.why, .kind = f.kind } };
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

    const AgentSink = struct {
        e: *Engine,
        source: []const u8,

        fn content(p: *anyopaque, text: []const u8) void {
            const s: *AgentSink = @ptrCast(@alignCast(p));
            s.e.queue.push(.{ .content = text });
        }

        fn reasoning(p: *anyopaque, text: []const u8) void {
            const s: *AgentSink = @ptrCast(@alignCast(p));
            s.e.queue.push(.{ .reasoning = text });
        }

        fn say(p: *anyopaque, text: []const u8) void {
            const s: *AgentSink = @ptrCast(@alignCast(p));
            s.e.notice("{s}", .{text});
        }

        fn step(p: *anyopaque, st: history.Step) void {
            const s: *AgentSink = @ptrCast(@alignCast(p));
            s.e.queue.push(.{ .step = st });
        }

        fn ask(p: *anyopaque, tool: []const u8, detail: []const u8) bool {
            const s: *AgentSink = @ptrCast(@alignCast(p));
            const a = s.e.job_arena.allocator();
            // "Allow for this session" is for that exact request.
            const key = std.fmt.allocPrint(a, "agent\x00{s}\x00{s}\x00{s}", .{ s.source, tool, detail }) catch return false;
            const title = std.fmt.allocPrint(a, "{s} wants to use {s}", .{ s.source, tool }) catch return false;
            return s.e.approve(key, title, detail) catch false;
        }
    };

    /// One answer from an installed agent, which runs its own tools.
    fn attemptAgent(e: *Engine, a: std.mem.Allocator, job: Job, endpoint: Endpoint, c: router.Candidate, messages: []const history.Message, first: bool) !Outcome {
        const agents = e.agents orelse return .{ .failed = .{ .why = "installed agents are not available" } };
        if (endpoint.program.len == 0) return .{ .failed = .{ .why = "it is not installed on this computer" } };
        const name = cli.name(endpoint.cli);
        e.queue.push(.{ .started = .{ .provider = endpoint.name, .model = c.model } });
        var sink: AgentSink = .{ .e = e, .source = name };
        // Clover's MCP servers go with it; the agent's own are switched off.
        var servers: std.ArrayList(cli.Mcp) = .empty;
        defer for (servers.items) |m| {
            for (m.env) |v| std.crypto.secureZero(u8, @constCast(v.value));
            std.crypto.secureZero(u8, @constCast(m.token));
        };
        for (job.mcp) |server| try servers.append(a, withSecrets(a, server) catch |x| {
            e.notice("MCP server {s}: {s}", .{ server.name, describe(x) });
            continue;
        });
        const outcome = agents.answer(a, job.chat, messages, .{
            .kind = endpoint.cli,
            .program = endpoint.program,
            .cwd = if (job.folder.len > 0) job.folder else job.scratch,
            .project = job.folder.len > 0,
            .mode = job.mode,
            .model = c.model,
            .effort = job.effort,
            .system = job.agent_system,
            .prompt = "",
            .mcp = servers.items,
            .home = try std.fs.path.join(a, &.{ std.fs.path.dirname(job.scratch) orelse job.scratch, "agent-config" }),
        }, .{ .ctx = &sink, .content = AgentSink.content, .reasoning = AgentSink.reasoning, .notice = AgentSink.say, .step = AgentSink.step, .approve = AgentSink.ask }, &e.cancel) catch |x| {
            const why = try std.fmt.allocPrint(a, "{s} could not be run: {s}", .{ name, describe(x) });
            if (first) try e.router.failed(c, .transient, why, util.nowSec(e.io));
            return .{ .failed = .{ .why = why, .kind = .transient } };
        };

        const answer = outcome.answer;
        if (outcome.pictures_left_out) e.notice("Pictures are not passed to {s}; it sees the text only.", .{name});

        const cancelled = e.cancel.load(.acquire);
        const failed = answer.problem.len > 0 and !cancelled;
        const produced = answer.content.items.len > 0 or answer.acted;
        const reported = answer.tokens_in != null and answer.tokens_out != null;
        const tokens_in = answer.tokens_in orelse util.estimateTokens(outcome.prompt_len);
        const tokens_out = answer.tokens_out orelse util.estimateTokens(answer.content.items.len + answer.reasoning.items.len);
        e.ledger.record(.{ .provider = c.provider, .model = c.model, .failed = failed, .tokens_in = if (produced or !failed) tokens_in else 0, .tokens_out = if (produced or !failed) tokens_out else 0, .estimated = !reported }) catch {};
        if (answer.plan) |plan| e.ledger.setPlan(c.provider, plan) catch {};

        if (failed) {
            const kind = agentFailure(answer.problem);
            if (first) try e.router.failed(c, kind, answer.problem, util.nowSec(e.io));
            // Nothing done yet: another provider can answer cleanly.
            if (!produced) return .{ .failed = .{ .why = answer.problem, .kind = kind } };
            e.notice("{s} stopped partway: {s}", .{ name, answer.problem });
        } else if (!cancelled) e.router.succeeded(c);
        if (cancelled and !produced) return error.Cancelled;

        const content = if (answer.content.items.len > 0) answer.content.items else if (failed) try std.fmt.allocPrint(a, "{s} stopped after using tools: {s}", .{ name, answer.problem }) else if (cancelled) "Stopped." else if (answer.refused) try std.fmt.allocPrint(a, "{s} ended without a reply after a request was not allowed.", .{name}) else "Done.";
        const m: history.Message = .{
            .role = .assistant,
            .content = content,
            .reasoning = answer.reasoning.items,
            .steps = answer.steps.items,
            .provider = endpoint.name,
            .model = c.model,
            .tokens_in = tokens_in,
            .tokens_out = tokens_out,
            .estimated = !reported,
            .time = util.nowSec(e.io),
        };
        return .{ .answered = try events.dupe(a, m) };
    }

    /// What a tool gave back, and whether that is an error (shown as failed).
    const ToolResult = struct {
        text: []const u8,
        failed: bool = false,

        fn fail(text: []const u8) ToolResult {
            return .{ .text = text, .failed = true };
        }
    };

    /// Asks the user, unless `key` was already allowed for this session.
    fn approve(e: *Engine, key: []const u8, title: []const u8, detail: []const u8) !bool {
        for (e.allowed.items) |k| if (std.mem.eql(u8, k, key)) return true;
        e.decided.reset();
        e.decision.store(.pending, .release);
        if (e.cancel.load(.acquire)) return false;
        e.queue.push(.{ .approval = .{ .title = title, .detail = detail } });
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

    /// For tools from outside Clover, whose effects it cannot know.
    fn approveExternal(e: *Engine, job: Job, source: []const u8, tool: []const u8, args: []const u8) !bool {
        if (job.mode == .full_access) return true;
        const a = e.job_arena.allocator();
        // "Allow for this session" is for the same tool on the same source.
        const key = try std.fmt.allocPrint(a, "tool\x00{s}\x00{s}", .{ source, tool });
        return e.approve(key, try std.fmt.allocPrint(a, "{s} wants to run {s}", .{ source, tool }), args);
    }

    fn runCoding(e: *Engine, a: std.mem.Allocator, job: Job, kind: coding.Kind, raw: []const u8) !ToolResult {
        const procs = e.shells orelse return .fail("Commands are not available.");
        const args = util.fromJson(coding.Args, a, raw) catch return .fail("The arguments were not understood.");
        var target: ?edits.Resolved = null;
        switch (kind) {
            .read_file, .write_file, .edit_file => target = edits.resolve(a, e.io, job.folder, args.path) catch |x| return .fail(failedWith(a, x)),
            else => {},
        }
        if (kind == .bash and args.command.len == 0) return .fail("No command was given.");
        if (kind == .write_file and args.content == null) return .fail("No content was given.");
        if (kind == .edit_file and args.new == null) return .fail("No `new` text was given.");
        if (try coding.ask(a, job.mode, kind, args, target)) |q| {
            if (!try e.approve(q.key, q.title, q.detail)) return .fail("The user did not allow this.");
        }
        switch (kind) {
            .read_file => return .{ .text = edits.read(a, e.io, target.?.path, args.offset, args.limit) catch |x| return .fail(failedWith(a, x)) },
            .write_file => {
                edits.write(e.io, target.?.path, args.content.?) catch |x| return .fail(failedWith(a, x));
                return .{ .text = try std.fmt.allocPrint(a, "Wrote {d} bytes to {s}.", .{ args.content.?.len, target.?.path }) };
            },
            .edit_file => {
                const n = edits.edit(a, e.io, target.?.path, args.old, args.new.?, args.replace_all) catch |x| return .fail(failedWith(a, x));
                return .{ .text = try std.fmt.allocPrint(a, "Replaced {d} in {s}.", .{ n, target.?.path }) };
            },
            .bash => return .{ .text = try e.command(a, job, procs, args) },
            .bash_output => {
                var left = @as(u32, @min(args.wait, coding.max_timeout_s)) * 10;
                while (left > 0 and !e.cancel.load(.acquire) and !procs.wait(args.id, 100)) left -= 1;
                const i = try procs.info(a, args.id, 16 * 1024) orelse return .fail("There is no command with that id.");
                return .{ .text = try coding.report(a, i) };
            },
            .bash_stop => return if (procs.stop(args.id)) .{ .text = "Stopped." } else .fail("There is no command with that id."),
        }
    }

    fn failedWith(a: std.mem.Allocator, x: anyerror) []const u8 {
        return std.fmt.allocPrint(a, "Failed: {s}.", .{coding.explain(x)}) catch "Failed.";
    }

    /// Runs a command and waits, until it ends, the turn is stopped, or it
    /// is left in the background (asked for, or its time is up).
    fn command(e: *Engine, a: std.mem.Allocator, job: Job, procs: *Shells, args: coding.Args) ![]const u8 {
        const id = procs.start(args.command, job.folder, args.background) catch |x| return failedWith(a, x);
        if (args.background) return std.fmt.allocPrint(a, "Command {d} started in the background. Read it with bash_output.", .{id});
        const seconds: u32 = if (args.timeout == 0) coding.default_timeout_s else @min(args.timeout, coding.max_timeout_s);
        var left: u32 = seconds * 20;
        e.to_background.store(false, .release);
        e.waiting_on.store(id, .release);
        defer e.waiting_on.store(0, .release);
        e.queue.push(.shells);
        while (!procs.wait(id, 50)) : (left -|= 1) {
            if (e.cancel.load(.acquire)) {
                _ = procs.stop(id);
                if (procs.wait(id, 2000)) break;
                // Something it started left its group and holds the output.
                procs.detach(id);
                return "The command was told to stop but has not ended.";
            }
            const asked = e.to_background.swap(false, .acq_rel);
            if (!asked and left > 0) continue;
            procs.detach(id);
            const i = (try procs.info(a, id, 4096)).?;
            return std.fmt.allocPrint(a, "{s}\n{s} It carries on as background command {d}; read it with bash_output.", .{ try coding.report(a, i), if (asked) "The user moved it to the background." else "It passed its time limit.", id });
        }
        const text = try coding.report(a, (try procs.info(a, id, 16 * 1024)).?);
        procs.remove(id);
        return text;
    }

    fn runTool(e: *Engine, a: std.mem.Allocator, job: Job, set: *const tools.Set, c: history.ToolCall) !ToolResult {
        const target = set.find(c.name) orelse return .fail("There is no such tool.");
        if (e.cancel.load(.acquire)) return .fail("Cancelled by the user.");
        const denied: ToolResult = .fail("The user did not allow this tool to run.");
        switch (target) {
            .coding => |kind| return e.runCoding(a, job, kind, c.arguments),
            .mcp => |m| {
                if (!try e.approveExternal(job, m.client.name, m.tool, c.arguments)) return denied;
                e.notice("Running {s} on {s}…", .{ m.tool, m.client.name });
                const r = m.client.call(a, m.tool, c.arguments) catch |x| {
                    const why = try std.fmt.allocPrint(a, "The tool failed: {s} {s}", .{ describe(x), m.client.err });
                    if (x != error.ServerError) e.pool.drop(m.client);
                    return .fail(why);
                };
                return .{ .text = if (r.failed) try std.mem.concat(a, u8, &.{ "Error: ", r.text }) else r.text, .failed = r.failed };
            },
            .use_skill, .read_skill_file, .run_skill_script => {
                const Args = struct { name: []const u8, path: []const u8 = "", script: []const u8 = "", args: []const []const u8 = &.{} };
                const args = util.fromJson(Args, a, c.arguments) catch return .fail("The arguments were not understood.");
                const skill = for (job.skills) |s| {
                    if (std.mem.eql(u8, s.name, args.name)) break s;
                } else return .fail("There is no such skill.");
                if (target == .run_skill_script) {
                    if (!try e.approveExternal(job, skill.name, args.script, c.arguments)) return denied;
                    const r = skills.run(a, e.io, skill, args.script, args.args) catch |x| return .fail(try std.fmt.allocPrint(a, "The script could not run: {s}", .{@errorName(x)}));
                    return .{ .text = try std.fmt.allocPrint(a, "{s}{s}", .{ if (r.failed) "The script failed.\n" else "", r.text }), .failed = r.failed };
                }
                const text = skills.read(a, e.io, skill, if (target == .use_skill) "" else args.path) catch return .fail("That could not be read.");
                return .{ .text = text };
            },
        }
    }
};

fn withSecrets(a: std.mem.Allocator, server: config.McpServer) !cli.Mcp {
    const env = try a.alloc(cli.Mcp.Var, server.env.len);
    for (server.env, env) |name, *v| v.* = .{ .name = name, .value = try secrets.get(a, try tools.Pool.account(a, server.name, name)) orelse return error.MissingSecret };
    const http = server.kind == .http;
    const token: []const u8 = if (http) try secrets.get(a, try tools.Pool.account(a, server.name, "token")) orelse "" else "";
    return .{ .name = server.name, .http = http, .command = server.command, .url = server.url, .env = env, .token = token };
}

/// What an agent's words for its failure mean to rotation.
fn agentFailure(why: []const u8) router.Failure {
    const has = struct {
        fn any(text: []const u8, words: []const []const u8) bool {
            for (words) |w| if (std.ascii.findIgnoreCase(text, w) != null) return true;
            return false;
        }
    }.any;
    if (has(why, &.{ "usage limit", "rate limit", "quota", "429" })) return .{ .rate_limited = null };
    if (has(why, &.{ "log in", "login", "sign in", "signed in", "api key", "unauthorized", "authenticat", "401" })) return .transient;
    if (has(why, &.{"model"})) return .model;
    return .request;
}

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
        error.SyntaxError, error.UnexpectedEndOfInput, error.UnexpectedToken, error.InvalidCharacter, error.InvalidNumber, error.Overflow, error.MissingField, error.DuplicateField, error.UnknownField, error.LengthMismatch => "the provider sent an invalid response; try again or choose another provider",
        error.OutOfMemory => "out of memory",
        error.EventQueueFull => "the event queue exceeded its memory limit",
        error.ResponseTooLarge => "the response exceeded the 16 MiB streaming limit",
        error.EventTooLarge => "a response event exceeded the 4 MiB limit",
        else => @errorName(e),
    };
}

test "keys are scrubbed from provider errors" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("bad key [key]!", redact(arena.allocator(), "bad key sk-123456!", "sk-123456"));
}
