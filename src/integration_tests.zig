//! The parts that talk to the outside: HTTP, the OS secret store, MCP
//! servers, and a whole chat turn against a mock provider.
const std = @import("std");
const builtin = @import("builtin");
const net = @import("core/net.zig");
const secrets = @import("core/secrets.zig");
const files = @import("core/files.zig");
const router = @import("core/router.zig");
const usage = @import("core/usage.zig");
const history = @import("core/history.zig");
const oauth = @import("core/oauth.zig");
const mcp = @import("mcp/client.zig");
const events = @import("chat/events.zig");
const tools = @import("chat/tools.zig");
const engine = @import("chat/engine.zig");
const skills = @import("skills/skills.zig");
const mock = @import("testing/mock_server.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;

const sse_head = "Content-Type: text/event-stream\r\n";
var asked_for_skill = std.atomic.Value(bool).init(false);

var flaky_calls = std.atomic.Value(u32).init(0);

fn handle(path: []const u8, head: []const u8, body: []const u8) mock.Reply {
    if (std.mem.eql(u8, path, "/limited/chat/completions"))
        return .{ .status = 429, .headers = "Content-Type: application/json\r\nRetry-After: 40\r\n", .body = "{\"error\":{\"message\":\"slow down\"}}" };
    if (std.mem.eql(u8, path, "/good/chat/completions")) {
        const quota = "Content-Type: text/event-stream\r\nx-ratelimit-remaining-requests: 41\r\n";
        if (std.mem.indexOf(u8, body, "SKILL-BODY-MARKER") == null) {
            asked_for_skill.store(true, .release);
            return .{ .headers = quota, .body = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"use_skill\",\"arguments\":\"{\\\"name\\\":\\\"greet\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n" };
        }
        return .{ .headers = quota, .body = "data: {\"choices\":[{\"delta\":{\"content\":\"Hello \"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"there\"},\"finish_reason\":\"stop\"}]}\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":2}}\n\ndata: [DONE]\n\n" };
    }
    // Limited twice, then answers.
    if (std.mem.eql(u8, path, "/flaky/chat/completions")) {
        if (flaky_calls.fetchAdd(1, .acq_rel) < 2) return .{ .status = 429, .body = "{\"error\":{\"message\":\"Provider returned error\"}}" };
        return .{ .headers = sse_head, .body = "data: {\"choices\":[{\"delta\":{\"content\":\"back\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n" };
    }
    if (std.mem.eql(u8, path, "/good/models"))
        return .{ .body = "{\"data\":[{\"id\":\"live-model\",\"context_length\":9000}]}" };
    if (std.mem.eql(u8, path, "/cut/chat/completions"))
        return .{ .headers = sse_head, .body = "data: {\"choices\":[{\"delta\":{\"content\":\"half\"}}]}\n\n" };
    if (std.mem.eql(u8, path, "/mcp")) {
        if (std.mem.indexOf(u8, head, "Authorization: Bearer tok") == null) return .{ .status = 401, .body = "" };
        if (std.mem.indexOf(u8, body, "\"initialize\"") != null)
            return .{ .headers = "Content-Type: application/json\r\nMcp-Session-Id: s1\r\n", .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}" };
        if (std.mem.indexOf(u8, body, "notifications/") != null) return .{ .status = 202, .body = "" };
        if (std.mem.indexOf(u8, head, "Mcp-Session-Id: s1") == null) return .{ .status = 400, .body = "" };
        if (std.mem.indexOf(u8, body, "tools/list") != null)
            return .{ .headers = sse_head, .body = "data: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"ping\"}]}}\n\n" };
        return .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"pong\"}]}}" };
    }
    return .{ .status = 404, .body = "{}" };
}

test "secrets round trip through the operating system's store" {
    const account = "test:clover-integration";
    secrets.set(gpa, account, "first-value") catch |e| switch (e) {
        // A machine with no keyring (headless Linux) cannot run this.
        error.SecretStoreUnavailable => return error.SkipZigTest,
        else => return e,
    };
    defer secrets.delete(gpa, account) catch {};
    try secrets.set(gpa, account, "second-value");
    const got = (try secrets.get(gpa, account)).?;
    defer secrets.wipe(gpa, got);
    try std.testing.expectEqualStrings("second-value", got);
    try secrets.delete(gpa, account);
    try std.testing.expect(try secrets.get(gpa, account) == null);
}

const Collected = struct {
    text: std.ArrayList(u8) = .empty,
    notices: usize = 0,
    messages: usize = 0,
    tool_result_ok: bool = false,
    tokens_in: u64 = 0,
    estimated: bool = true,
    done: bool = false,
    err: [600]u8 = undefined,
    err_len: usize = 0,

    fn wake(_: *anyopaque) void {}

    fn drain(c: *Collected, q: *events.Queue) !void {
        while (!c.done) {
            var batch = q.take();
            defer batch.deinit(gpa);
            for (batch.items) |*o| {
                defer o.arena.deinit();
                switch (o.event) {
                    .content => |t| try c.text.appendSlice(gpa, t),
                    .notice => c.notices += 1,
                    .message => |m| {
                        c.messages += 1;
                        if (m.role == .tool) c.tool_result_ok = std.mem.indexOf(u8, m.content, "SKILL-BODY-MARKER") != null;
                        if (m.role == .assistant) {
                            c.tokens_in = m.tokens_in;
                            c.estimated = m.estimated;
                        }
                    },
                    .done => |d| {
                        c.err_len = @min(d.err.len, c.err.len);
                        @memcpy(c.err[0..c.err_len], d.err[0..c.err_len]);
                        c.done = true;
                    },
                    else => {},
                }
            }
            if (!c.done) try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
    }
};

test "a turn fails over, runs a skill tool, streams and counts" {
    const server = try mock.Server.start(gpa, io, handle);
    defer server.stop(gpa);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root: files.Root = .{ .io = io, .dir = tmp.dir, .path = "" };
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    try root.write("skills/greet/SKILL.md", "---\nname: greet\ndescription: how to greet\n---\nSKILL-BODY-MARKER say hello\n");

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var found: std.ArrayList(skills.Skill) = .empty;
    try skills.scan(a, io, try std.fs.path.join(a, &.{ base, "skills" }), &found);
    try std.testing.expectEqual(1, found.items.len);

    var route: router.Router = .{ .gpa = gpa, .io = io };
    defer route.deinit();
    var ledger = try usage.Ledger.load(gpa, root);
    defer ledger.deinit();
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var pool: tools.Pool = .{ .gpa = gpa, .io = io, .environ = &environ };
    defer pool.deinit();
    var collected: Collected = .{};
    defer collected.text.deinit(gpa);
    var queue: events.Queue = .{ .gpa = gpa, .io = io, .wake = Collected.wake, .wake_ctx = &collected };
    defer queue.deinit();
    var e: engine.Engine = .{ .gpa = gpa, .io = io, .router = &route, .ledger = &ledger, .pool = &pool, .queue = &queue };
    defer e.deinit();

    const limited = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/limited", .{server.port});
    const good = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/good", .{server.port});
    try e.start(.{
        .endpoints = &.{ .{ .id = "t-limited", .name = "Limited", .base_url = limited, .keyless = true }, .{ .id = "t-good", .name = "Good", .base_url = good, .keyless = true } },
        .candidates = &.{ .{ .provider = "t-limited", .model = "m1" }, .{ .provider = "t-good", .model = "m2" } },
        .messages = &.{.{ .role = .user, .content = "hi" }},
        .skills = found.items,
    });
    try collected.drain(&queue);
    e.join();
    try std.testing.expectEqualStrings("", collected.err[0..collected.err_len]);
    try std.testing.expectEqualStrings("Hello there", collected.text.items);
    try std.testing.expect(asked_for_skill.load(.acquire));
    try std.testing.expect(collected.tool_result_ok);
    try std.testing.expectEqual(3, collected.messages);
    try std.testing.expectEqual(11, collected.tokens_in);
    try std.testing.expect(!collected.estimated);
    try std.testing.expect(collected.notices >= 1);
    const rested = route.status("t-limited");
    try std.testing.expect(rested.until > 0);
    try std.testing.expect(std.mem.indexOf(u8, rested.why(), "slow down") != null);
    try std.testing.expectEqual(41, ledger.quota("t-good").?.requests_left);
}

test "an answer cut off midway is kept and reported, not regenerated" {
    const server = try mock.Server.start(gpa, io, handle);
    defer server.stop(gpa);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root: files.Root = .{ .io = io, .dir = tmp.dir, .path = "" };
    var route: router.Router = .{ .gpa = gpa, .io = io };
    defer route.deinit();
    var ledger = try usage.Ledger.load(gpa, root);
    defer ledger.deinit();
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var pool: tools.Pool = .{ .gpa = gpa, .io = io, .environ = &environ };
    defer pool.deinit();
    var collected: Collected = .{};
    defer collected.text.deinit(gpa);
    var queue: events.Queue = .{ .gpa = gpa, .io = io, .wake = Collected.wake, .wake_ctx = &collected };
    defer queue.deinit();
    var e: engine.Engine = .{ .gpa = gpa, .io = io, .router = &route, .ledger = &ledger, .pool = &pool, .queue = &queue };
    defer e.deinit();
    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/cut", .{server.port});
    try e.start(.{
        .endpoints = &.{.{ .id = "t-cut", .name = "Cut", .base_url = url, .keyless = true }},
        .candidates = &.{.{ .provider = "t-cut", .model = "m" }},
        .messages = &.{.{ .role = .user, .content = "hi" }},
    });
    try collected.drain(&queue);
    try std.testing.expectEqualStrings("half", collected.text.items);
    try std.testing.expectEqual(1, collected.messages);
    try std.testing.expect(collected.estimated);
    try std.testing.expect(collected.notices >= 1);
}

test "a rate limited request is retried until it is answered" {
    const server = try mock.Server.start(gpa, io, handle);
    defer server.stop(gpa);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root: files.Root = .{ .io = io, .dir = tmp.dir, .path = "" };
    var route: router.Router = .{ .gpa = gpa, .io = io };
    defer route.deinit();
    var ledger = try usage.Ledger.load(gpa, root);
    defer ledger.deinit();
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var pool: tools.Pool = .{ .gpa = gpa, .io = io, .environ = &environ };
    defer pool.deinit();
    var collected: Collected = .{};
    defer collected.text.deinit(gpa);
    var queue: events.Queue = .{ .gpa = gpa, .io = io, .wake = Collected.wake, .wake_ctx = &collected };
    defer queue.deinit();
    var e: engine.Engine = .{ .gpa = gpa, .io = io, .router = &route, .ledger = &ledger, .pool = &pool, .queue = &queue, .retry_base_ms = 1 };
    defer e.deinit();
    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/flaky", .{server.port});
    try e.start(.{
        .endpoints = &.{.{ .id = "t-flaky", .name = "Flaky", .base_url = url, .keyless = true }},
        .candidates = &.{.{ .provider = "t-flaky", .model = "m" }},
        .messages = &.{.{ .role = .user, .content = "hi" }},
    });
    try collected.drain(&queue);
    try std.testing.expectEqualStrings("", collected.err[0..collected.err_len]);
    try std.testing.expectEqualStrings("back", collected.text.items);
    try std.testing.expectEqual(3, flaky_calls.load(.acquire));
}

test "MCP over stdio: tools, a call, and a secret in the environment" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin:/usr/local/bin");
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try std.process.currentPath(io, &cwd_buf)];
    const script = try std.fs.path.join(gpa, &.{ cwd, "test", "fake_mcp.py" });
    defer gpa.free(script);
    const c = try mcp.Client.connect(gpa, io, .{
        .server = .{ .name = "fake", .command = &.{ "python3", "-I", script } },
        .env = &.{.{ .name = "CLOVER_TEST_VAR", .value = "from-store" }},
        .environ = &environ,
    });
    defer c.deinit();
    try std.testing.expectEqual(2, c.tools.len);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const r = try c.call(arena.allocator(), "echo", "{\"text\":\"ok\"}");
    try std.testing.expectEqualStrings("ok", r.text);
    const v = try c.call(arena.allocator(), "env", "{}");
    try std.testing.expectEqualStrings("from-store", v.text);
}

test "MCP over HTTP: session, event stream and a bearer token" {
    const server = try mock.Server.start(gpa, io, handle);
    defer server.stop(gpa);
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/mcp", .{server.port});
    const c = try mcp.Client.connect(gpa, io, .{ .server = .{ .name = "h", .kind = .http, .url = url }, .token = "tok", .environ = &environ });
    defer c.deinit();
    try std.testing.expectEqualStrings("ping", c.tools[0].name);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expectEqualStrings("pong", (try c.call(arena.allocator(), "ping", "{}")).text);
    try std.testing.expectError(error.Unauthorized, mcp.Client.connect(gpa, io, .{ .server = .{ .name = "h", .kind = .http, .url = url }, .environ = &environ }));
}

test "the OAuth listener takes the browser's callback" {
    var flow = try oauth.Flow.start(io);
    defer flow.deinit();
    const url = try flow.url(gpa);
    defer gpa.free(url);
    try std.testing.expect(std.mem.indexOf(u8, url, "code_challenge_method=S256") != null);
    const Browser = struct {
        fn run(port: u16, state: [22]u8) void {
            var buf: [256]u8 = undefined;
            for ([_][]const u8{ "wrong", &state }, 0..) |s, i| {
                const u = std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/callback?code=c{d}&state={s}", .{ port, i, s }) catch return;
                const r = net.fetch(gpa, .{ .url = u }, 4096) catch return;
                r.deinit(gpa);
            }
        }
    };
    const t = try std.Thread.spawn(.{}, Browser.run, .{ flow.port, flow.state });
    defer t.join();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expectEqualStrings("c1", try flow.wait(arena.allocator()));
}

test "an old model list of a connected provider is renewed in the background" {
    const registry = @import("core/registry.zig");
    const App = @import("app.zig").App;
    const server = try mock.Server.start(gpa, io, handle);
    defer server.stop(gpa);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    var buf: [400]u8 = undefined;
    try tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = try std.fmt.bufPrint(&buf, "{{\"providers\":[{{\"id\":\"mine\"}}],\"custom\":[{{\"id\":\"mine\",\"name\":\"Mine\",\"base_url\":\"http://127.0.0.1:{d}/good\",\"keyless\":true}}]}}", .{server.port}) });
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    const app = try App.create(gpa, io, &environ, dir);
    defer app.destroy();
    app.live = true;
    app.refreshModels();
    while (app.tasks.active.load(.acquire) > 0) try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    _ = app.drain();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const got = registry.discovered(arena.allocator(), app.root, "mine");
    try std.testing.expectEqual(1, got.len);
    try std.testing.expectEqual(9000, got[0].context);
    try std.testing.expect(!app.tasks.status.getPtr(.refresh).running);
}

// Opt in with CLOVER_LIVE=1: real public model lists, read and chosen from.
test "live: model lists say what is free" {
    if (std.c.getenv("CLOVER_LIVE") == null) return error.SkipZigTest;
    const catalog = @import("catalog/catalog.zig");
    const registry = @import("core/registry.zig");
    const openai = @import("providers/openai.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root: files.Root = .{ .io = io, .dir = tmp.dir, .path = "" };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for (catalog.builtin_providers) |p| {
        for ([_][]const u8{ "openrouter", "kilo-code", "ovhcloud", "llm7", "nvidia", "sambanova" }) |id| {
            if (std.mem.eql(u8, p.id, id)) break;
        } else continue;
        const r = try net.fetch(a, .{ .url = try std.fmt.allocPrint(a, "{s}/models", .{p.base_url}), .idle_timeout = 30 }, 4 << 20);
        try std.testing.expectEqual(200, r.status);
        try registry.saveDiscovered(gpa, root, p.id, try openai.modelList(a, r.body), 1);
        var free: usize = 0;
        var sized: usize = 0;
        const all = try registry.entries(a, root, p);
        for (all) |m| {
            free += @intFromBool(m.free);
            sized += @intFromBool(m.context > 0);
        }
        var picked: std.ArrayList(router.Candidate) = .empty;
        try registry.candidates(a, root, p, "", &picked);
        std.debug.print("{s}: {d} listed, {d} free, {d} with context; rotation:", .{ p.id, all.len, free, sized });
        for (picked.items) |c| std.debug.print(" {s}", .{c.model});
        std.debug.print("\n", .{});
        try std.testing.expect(picked.items.len > 0);
    }
}

// Opt in with CLOVER_LIVE=1: one real request to OVHcloud's keyless free
// endpoint, to prove the whole path against a service Clover did not write.
test "live: a keyless provider answers" {
    if (std.c.getenv("CLOVER_LIVE") == null) return error.SkipZigTest;
    const catalog = @import("catalog/catalog.zig");
    const registry = @import("core/registry.zig");
    const provider = for (catalog.builtin_providers) |p| {
        if (std.mem.eql(u8, p.id, "ovhcloud")) break p;
    } else return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root: files.Root = .{ .io = io, .dir = tmp.dir, .path = "" };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var candidates: std.ArrayList(router.Candidate) = .empty;
    try registry.candidates(arena.allocator(), root, provider, "", &candidates);
    var route: router.Router = .{ .gpa = gpa, .io = io };
    defer route.deinit();
    var ledger = try usage.Ledger.load(gpa, root);
    defer ledger.deinit();
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var pool: tools.Pool = .{ .gpa = gpa, .io = io, .environ = &environ };
    defer pool.deinit();
    var collected: Collected = .{};
    defer collected.text.deinit(gpa);
    var queue: events.Queue = .{ .gpa = gpa, .io = io, .wake = Collected.wake, .wake_ctx = &collected };
    defer queue.deinit();
    var e: engine.Engine = .{ .gpa = gpa, .io = io, .router = &route, .ledger = &ledger, .pool = &pool, .queue = &queue };
    defer e.deinit();
    try e.start(.{
        .endpoints = &.{.{ .id = provider.id, .name = provider.name, .base_url = provider.base_url, .keyless = true }},
        .candidates = candidates.items,
        .messages = &.{.{ .role = .user, .content = "Reply with the single word: OK" }},
    });
    try collected.drain(&queue);
    for (candidates.items) |c| std.debug.print("candidate {s}\n", .{c.model});
    std.debug.print("answer: {s}\nerror: {s}\ntokens in {d} estimated {}\n", .{ collected.text.items, collected.err[0..collected.err_len], collected.tokens_in, collected.estimated });
    if (ledger.quota(provider.id)) |q| std.debug.print("quota: {d}/{d} requests\n", .{ q.requests_left, q.requests_limit });
    try std.testing.expect(collected.err_len == 0 and collected.messages == 1);
}

test "HTTP reuses a connection without leaking POST headers or body into GET" {
    const S = struct {
        fn reply(path: []const u8, head: []const u8, body: []const u8) mock.Reply {
            if (std.mem.eql(u8, path, "/first") and std.mem.startsWith(u8, head, "POST ") and
                std.mem.indexOf(u8, head, "Authorization: Bearer test") != null and std.mem.eql(u8, body, "hello"))
                return .{ .body = "first", .keep_alive = true };
            if (std.mem.eql(u8, path, "/second") and std.mem.startsWith(u8, head, "GET ") and
                std.mem.indexOf(u8, head, "Authorization:") == null and body.len == 0)
                return .{ .body = "second" };
            return .{ .status = 400, .body = "bad request state" };
        }
    };
    const server = try mock.Server.start(gpa, io, S.reply);
    defer server.stop(gpa);
    var buf: [128]u8 = undefined;
    const first = try net.fetch(gpa, .{ .method = "POST", .url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/first", .{server.port}), .body = "hello", .headers = &.{.{ .name = "Authorization", .value = "Bearer test" }} }, 1024);
    defer first.deinit(gpa);
    try std.testing.expectEqualStrings("first", first.body);
    const second = try net.fetch(gpa, .{ .url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/second", .{server.port}) }, 1024);
    defer second.deinit(gpa);
    try std.testing.expectEqualStrings("second", second.body);
    try std.testing.expectEqual(1, server.accepted.load(.acquire));
}

test "malformed provider responses are contained and the engine can answer again" {
    const S = struct {
        fn reply(path: []const u8, _: []const u8, _: []const u8) mock.Reply {
            if (std.mem.startsWith(u8, path, "/broken")) return .{ .headers = sse_head, .body = "data: {\n\n" };
            if (std.mem.startsWith(u8, path, "/partial")) return .{ .headers = sse_head, .body = "data: {\"choices\":[{\"delta\":{\"content\":\"half\"}}]}\n\ndata: {\n\n" };
            return .{ .headers = sse_head, .body = "data: {\"choices\":[{\"delta\":{\"content\":\"ready\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n" };
        }
    };
    const server = try mock.Server.start(gpa, io, S.reply);
    defer server.stop(gpa);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root: files.Root = .{ .io = io, .dir = tmp.dir, .path = "" };
    var route: router.Router = .{ .gpa = gpa, .io = io };
    defer route.deinit();
    var ledger = try usage.Ledger.load(gpa, root);
    defer ledger.deinit();
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    var pool: tools.Pool = .{ .gpa = gpa, .io = io, .environ = &environ };
    defer pool.deinit();
    var collected: Collected = .{};
    defer collected.text.deinit(gpa);
    var queue: events.Queue = .{ .gpa = gpa, .io = io, .wake = Collected.wake, .wake_ctx = &collected };
    defer queue.deinit();
    var e: engine.Engine = .{ .gpa = gpa, .io = io, .router = &route, .ledger = &ledger, .pool = &pool, .queue = &queue };
    defer e.deinit();
    e.retry_base_ms = 1;
    for ([_][]const u8{ "broken", "partial", "healthy" }) |kind| {
        collected.text.clearRetainingCapacity();
        collected = .{ .text = collected.text };
        var buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/{s}", .{ server.port, kind });
        try e.start(.{
            .endpoints = &.{.{ .id = kind, .name = kind, .base_url = url, .keyless = true }},
            .candidates = &.{.{ .provider = kind, .model = "m" }},
            .messages = &.{.{ .role = .user, .content = "hi" }},
        });
        try collected.drain(&queue);
        if (std.mem.eql(u8, kind, "broken")) {
            try std.testing.expectEqual(0, collected.messages);
            try std.testing.expect(std.mem.indexOf(u8, collected.err[0..collected.err_len], "invalid response") != null);
        } else if (std.mem.eql(u8, kind, "partial")) {
            try std.testing.expectEqualStrings("half", collected.text.items);
            try std.testing.expectEqual(1, collected.messages);
            try std.testing.expect(collected.notices > 0);
        } else {
            try std.testing.expectEqualStrings("ready", collected.text.items);
            try std.testing.expectEqual(0, collected.err_len);
        }
        try std.testing.expect(!e.busy());
    }
}
