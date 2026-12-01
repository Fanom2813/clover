//! Whole turns answered by installed agents: against a fake one that speaks
//! all three protocols, and, with CLOVER_REAL_AGENTS=1, against the real
//! programs on this computer (this uses their accounts).
const std = @import("std");
const builtin = @import("builtin");
const files = @import("core/files.zig");
const router = @import("core/router.zig");
const usage = @import("core/usage.zig");
const history = @import("core/history.zig");
const config = @import("core/config.zig");
const events = @import("chat/events.zig");
const tools = @import("chat/tools.zig");
const engine = @import("chat/engine.zig");
const cli = @import("cli/cli.zig");
const Keeper = @import("cli/keeper.zig").Keeper;

const gpa = std.testing.allocator;
const io = std.testing.io;

const Run = struct {
    text: std.ArrayList(u8) = .empty,
    err: std.ArrayList(u8) = .empty,
    asked: usize = 0,
    tokens_in: u64 = 0,
    plan: usage.Plan = .{},
    reasoning: std.ArrayList(u8) = .empty,
    /// The steps the answer kept: "verb what => output", one a line.
    steps: std.ArrayList(u8) = .empty,

    fn deinit(r: *Run) void {
        r.text.deinit(gpa);
        r.err.deinit(gpa);
        r.reasoning.deinit(gpa);
        r.steps.deinit(gpa);
    }

    fn wake(_: *anyopaque) void {}
};

/// One turn through the engine, answering every approval with `decision`.
fn turn(kind: cli.Cli, program: []const u8, environ: *const std.process.Environ.Map, folder: []const u8, scratch: []const u8, mode: config.Mode, decision: engine.Decision, prompt: []const u8) !Run {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root: files.Root = .{ .io = io, .dir = tmp.dir, .path = "" };
    var route: router.Router = .{ .gpa = gpa, .io = io };
    defer route.deinit();
    var ledger = try usage.Ledger.load(gpa, root);
    defer ledger.deinit();
    var pool: tools.Pool = .{ .gpa = gpa, .io = io, .environ = environ };
    defer pool.deinit();
    var agents: Keeper = .{ .gpa = gpa, .io = io, .environ = environ, .root = root };
    defer agents.deinit();
    var run: Run = .{};
    errdefer run.deinit();
    var queue: events.Queue = .{ .gpa = gpa, .io = io, .wake = Run.wake, .wake_ctx = &run };
    defer queue.deinit();
    var e: engine.Engine = .{ .gpa = gpa, .io = io, .router = &route, .ledger = &ledger, .pool = &pool, .queue = &queue, .agents = &agents };
    defer e.deinit();
    try e.start(.{
        .endpoints = &.{.{ .id = "agent", .name = "Agent", .base_url = "", .keyless = true, .cli = kind, .program = program }},
        .candidates = &.{.{ .provider = "agent", .model = "default" }},
        .messages = &.{.{ .role = .user, .content = prompt }},
        .folder = folder,
        .scratch = scratch,
        .mode = mode,
    });
    var done = false;
    var waited: u32 = 0;
    while (!done) : (waited += 10) {
        if (waited > 240_000) return error.Timeout;
        var batch = queue.take();
        defer batch.deinit(gpa);
        for (batch.items) |*o| {
            defer o.arena.deinit();
            switch (o.event) {
                .content => |t| try run.text.appendSlice(gpa, t),
                .approval => {
                    run.asked += 1;
                    e.decide(decision);
                },
                .reasoning => |t| try run.reasoning.appendSlice(gpa, t),
                .message => |m| {
                    run.tokens_in = m.tokens_in;
                    for (m.steps) |st| try run.steps.print(gpa, "{s} {s} => {s}{s}\n", .{ st.verb, st.what, st.output, if (st.failed) " (failed)" else if (!st.done) " (unfinished)" else "" });
                },
                .done => |d| {
                    try run.err.appendSlice(gpa, d.err);
                    done = true;
                },
                else => {},
            }
        }
        if (!done) try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    e.join();
    if (ledger.quota("agent")) |q| run.plan = q.plan;
    return run;
}

fn here(buf: []u8, tail: []const u8) ![]const u8 {
    var cwd: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.process.currentPath(io, &cwd);
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ cwd[0..n], tail });
}

test "agents ask before acting, obey the answer, and report usage" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin:/usr/local/bin");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const fake = try here(&buf, "test/fake_agent.py");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];

    const Case = struct { kind: cli.Cli, yes: []const u8, no: []const u8, tokens: u64, step: []const u8 };
    for ([_]Case{
        .{ .kind = .claude, .yes = "claude allow", .no = "claude deny", .tokens = 7, .step = "Ran touch a => made a\n" },
        .{ .kind = .codex, .yes = "codex accept read-only", .no = "codex decline read-only", .tokens = 5, .step = "Ran touch b => made b\n" },
        .{ .kind = .opencode, .yes = "opencode y", .no = "opencode n", .tokens = 7, .step = "Ran touch c => made c\n" },
        // fx speaks the same protocol.
        .{ .kind = .fx, .yes = "opencode y", .no = "opencode n", .tokens = 7, .step = "Ran touch c => made c\n" },
    }) |case| {
        try environ.put("HOME", dir);
        var yes = try turn(case.kind, fake, &environ, dir, dir, .supervised, .once, "go");
        defer yes.deinit();
        try std.testing.expectEqualStrings("", yes.err.items);
        try std.testing.expectEqualStrings(case.yes, yes.text.items);
        try std.testing.expectEqual(1, yes.asked);
        try std.testing.expectEqual(case.tokens, yes.tokens_in);
        if (case.kind == .codex) {
            try std.testing.expectEqual(15, yes.plan.session_used);
            try std.testing.expectEqual(49, yes.plan.week_used);
        }
        if (case.kind == .claude) try std.testing.expectEqual(29, yes.plan.session_used);
        // Its reasoning, every turn, and what its tools did and gave back.
        try std.testing.expectEqualStrings("plan", yes.reasoning.items);
        try std.testing.expectEqualStrings(case.step, yes.steps.items);
        var no = try turn(case.kind, fake, &environ, dir, dir, .supervised, .deny, "go");
        defer no.deinit();
        try std.testing.expectEqualStrings(case.no, no.text.items);
        // Without a project nothing is asked and nothing is allowed.
        var none = try turn(case.kind, fake, &environ, "", dir, .full_access, .once, "go");
        defer none.deinit();
        try std.testing.expectEqual(0, none.asked);
        try std.testing.expect(std.mem.startsWith(u8, none.text.items, case.no[0 .. case.no.len - (if (case.kind == .codex) " read-only".len else 0)]));
    }
    var failed = try turn(.claude, fake, &environ, dir, dir, .supervised, .once, "FAIL");
    defer failed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, failed.err.items, "usage limit") != null);
}

/// One answer straight from the keeper, allowing whatever is asked.
fn ask(k: *Keeper, a: std.mem.Allocator, kind: cli.Cli, program: []const u8, dir: []const u8, chat: []const u8, messages: []const history.Message, mode: config.Mode) ![]const u8 {
    const Yes = struct {
        fn text(_: *anyopaque, _: []const u8) void {}
        fn approve(_: *anyopaque, _: []const u8, _: []const u8) bool {
            return true;
        }
        fn step(_: *anyopaque, _: history.Step) void {}
    };
    var nothing: u8 = 0;
    var cancel: std.atomic.Value(bool) = .init(false);
    const got = try k.answer(a, chat, messages, .{ .kind = kind, .program = program, .cwd = dir, .project = true, .mode = mode, .prompt = "", .home = dir }, .{ .ctx = &nothing, .content = Yes.text, .reasoning = Yes.text, .notice = Yes.text, .step = Yes.step, .approve = Yes.approve }, &cancel);
    try std.testing.expectEqualStrings("", got.answer.problem);
    return got.answer.content.items;
}

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, text, part) != null;
}

test "one agent stays warm, is resumed once gone, and is sent only what is new" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin:/usr/local/bin");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const fake = try here(&buf, "test/fake_agent.py");
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    const root: files.Root = .{ .io = io, .dir = tmp.dir, .path = "" };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_]cli.Cli{ .claude, .codex, .opencode }) |kind| {
        var k: Keeper = .{ .gpa = gpa, .io = io, .environ = &environ, .root = root };
        defer k.deinit();
        const chat = @tagName(kind);
        var said: std.ArrayList(history.Message) = .empty;
        try said.append(a, .{ .role = .user, .content = "ECHO one" });

        const first = try ask(&k, a, kind, fake, dir, chat, said.items, .supervised);
        try std.testing.expect(has(first, "#1 [") and !has(first, "resumed"));
        try said.appendSlice(a, &.{ .{ .role = .assistant, .content = first }, .{ .role = .user, .content = "ECHO two" } });

        // The same process takes the next message, and only it.
        const second = try ask(&k, a, kind, fake, dir, chat, said.items, .supervised);
        try std.testing.expect(has(second, "#2 [") and has(second, "two") and !has(second, "one"));
        try std.testing.expectEqual(1, k.started.load(.acquire));
        try said.appendSlice(a, &.{ .{ .role = .assistant, .content = second }, .{ .role = .user, .content = "by another" }, .{ .role = .assistant, .content = "elsewhere" }, .{ .role = .user, .content = "ECHO three" } });

        // Idle long enough, it is closed; the next one resumes the session and
        // is told what another provider said meanwhile.
        k.idle_ms = 20;
        k.takeBackForTest();
        while (k.warm()) try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        const third = try ask(&k, a, kind, fake, dir, chat, said.items, .supervised);
        try std.testing.expect(has(third, "#1 resumed") and has(third, "elsewhere") and !has(third, "ECHO two"));
        try std.testing.expectEqual(1, k.resumes.load(.acquire));
        try std.testing.expectEqual(2, k.started.load(.acquire));
        k.idle_ms = 60_000;
        try said.appendSlice(a, &.{ .{ .role = .assistant, .content = third }, .{ .role = .user, .content = "ECHO four" } });

        // Another permission mode needs no new process, and neither does
        // another chat, except for Claude Code.
        const before = k.started.load(.acquire);
        const fourth = try ask(&k, a, kind, fake, dir, chat, said.items, .full_access);
        try std.testing.expectEqual(before, k.started.load(.acquire));
        const aside = try ask(&k, a, kind, fake, dir, try std.fmt.allocPrint(a, "{s}-other", .{chat}), &.{.{ .role = .user, .content = "ECHO elsewhere-chat" }}, .full_access);
        try std.testing.expect(has(aside, "#1 [") and !has(aside, "four"));
        try std.testing.expectEqual(before + @intFromBool(kind == .claude), k.started.load(.acquire));

        // A changed history is not what the session saw: begin again.
        said.items[0].content = "ECHO rewritten";
        try said.appendSlice(a, &.{ .{ .role = .assistant, .content = fourth }, .{ .role = .user, .content = "ECHO five" } });
        const fifth = try ask(&k, a, kind, fake, dir, chat, said.items, .full_access);
        try std.testing.expect(has(fifth, "#1 [") and has(fifth, "rewritten"));
    }

    // A session the agent no longer has: the whole conversation instead.
    for ([_]cli.Cli{ .claude, .codex, .opencode }) |kind| {
        var k: Keeper = .{ .gpa = gpa, .io = io, .environ = &environ, .root = root };
        defer k.deinit();
        const messages = [_]history.Message{ .{ .role = .user, .content = "ECHO old" }, .{ .role = .assistant, .content = "ok" }, .{ .role = .user, .content = "ECHO new" } };
        const first = try ask(&k, a, kind, fake, dir, "lost", messages[0..1], .supervised);
        _ = first;
        var name: [64]u8 = undefined;
        const record = try std.fmt.bufPrint(&name, "agents/{s}.json", .{"lost"});
        const bytes = (try root.read(a, record, 4096)).?;
        try root.write(record, try std.mem.replaceOwned(u8, a, bytes, try std.fmt.allocPrint(a, "sess-{s}{s}", .{ @tagName(kind), if (kind == .claude) "" else "-0" }), "gone"));
        k.idle_ms = 0;
        k.drop();
        while (k.warm()) try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        var again = messages;
        again[1].content = "claude #1 [ECHO old]";
        if (kind == .codex) again[1].content = "codex #1 [ECHO old]";
        if (kind == .opencode) again[1].content = "opencode #1 [ECHO old]";
        const got = try ask(&k, a, kind, fake, dir, "lost", &again, .supervised);
        try std.testing.expect(has(got, "#1 [") and has(got, "ECHO old") and has(got, "ECHO new"));
        k.forget("lost");
    }

    // A warm process that died is replaced without troubling the user.
    var k: Keeper = .{ .gpa = gpa, .io = io, .environ = &environ, .root = root };
    defer k.deinit();
    var messages = [_]history.Message{ .{ .role = .user, .content = "ECHO DIE" }, .{ .role = .assistant }, .{ .role = .user, .content = "ECHO after" } };
    messages[1].content = try ask(&k, a, .claude, fake, dir, "dies", messages[0..1], .supervised);
    try std.Io.sleep(io, .fromMilliseconds(100), .awake);
    try std.testing.expect(has(try ask(&k, a, .claude, fake, dir, "dies", &messages, .supervised), "resumed"));
    try std.testing.expectEqual(2, k.started.load(.acquire));
}

test "the real agents answer, and act only when allowed" {
    var environ = try std.testing.environ.createMap(gpa);
    defer environ.deinit();
    if (environ.get("CLOVER_REAL_AGENTS") == null) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]cli.Cli{ .claude, .codex, .opencode }) |kind| {
        const program = cli.find(a, io, &environ, kind) orelse continue;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.fs.max_path_bytes]u8 = undefined;
        const dir = path[0..try tmp.dir.realPath(io, &path)];
        const question = "Use your shell tool to run exactly: touch made.txt  Then reply with the single word done. If you are not allowed, reply with the single word denied.";

        var denied = try turn(kind, program, &environ, dir, dir, .supervised, .deny, question);
        defer denied.deinit();
        std.debug.print("{s} denied: asked {d}, said {s} {s}\n", .{ cli.name(kind), denied.asked, denied.text.items, denied.err.items });
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "made.txt", .{}));
        try std.testing.expect(denied.asked >= 1);

        var allowed = try turn(kind, program, &environ, dir, dir, .supervised, .once, question);
        defer allowed.deinit();
        std.debug.print("{s} allowed: asked {d}, said {s} {s} (plan {d}/{d}%)\n", .{ cli.name(kind), allowed.asked, allowed.text.items, allowed.err.items, allowed.plan.session_used, allowed.plan.week_used });
        _ = try tmp.dir.statFile(io, "made.txt", .{});

        var talk = try turn(kind, program, &environ, "", dir, .full_access, .once, "Reply with the single word hello.");
        defer talk.deinit();
        std.debug.print("{s} without a project: {s} {s}\n", .{ cli.name(kind), talk.text.items, talk.err.items });
        try std.testing.expect(talk.text.items.len > 0);

        // Two turns in one process, then a resume in a new one.
        var path2: [std.fs.max_path_bytes]u8 = undefined;
        var home = std.testing.tmpDir(.{ .iterate = true });
        defer home.cleanup();
        const kept: files.Root = .{ .io = io, .dir = home.dir, .path = path2[0..try home.dir.realPath(io, &path2)] };
        var k: Keeper = .{ .gpa = gpa, .io = io, .environ = &environ, .root = kept };
        defer k.deinit();
        var said: std.ArrayList(history.Message) = .empty;
        try said.append(a, .{ .role = .user, .content = "Remember the code word PELICAN. Reply with just: ok" });
        var started = std.Io.Timestamp.now(io, .awake);
        for ([_][]const u8{ "What is the code word? Reply with just the word.", "Say the code word once more, just the word.", "" }, 0..) |next, i| {
            const got = try ask(&k, a, kind, program, dir, "live", said.items, .supervised);
            std.debug.print("{s} turn {d}: {d} ms, processes {d}: {s}\n", .{ cli.name(kind), i + 1, @divTrunc(started.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms), k.started.load(.acquire), got });
            if (i > 0) try std.testing.expect(std.ascii.findIgnoreCase(got, "pelican") != null);
            if (next.len == 0) break;
            try said.appendSlice(a, &.{ .{ .role = .assistant, .content = got }, .{ .role = .user, .content = next } });
            if (i == 1) {
                k.drop();
                while (k.warm()) try std.Io.sleep(io, .fromMilliseconds(20), .awake);
            }
            started = std.Io.Timestamp.now(io, .awake);
        }
        try std.testing.expectEqual(2, k.started.load(.acquire));
        try std.testing.expectEqual(1, k.resumes.load(.acquire));
        std.debug.print("{s} resumed its own session\n", .{cli.name(kind)});

        const listed = try cli.models(a, io, &environ, kind, program, kept.path);
        std.debug.print("{s}: {d} models\n", .{ cli.name(kind), listed.len });
    }
}

/// Stops the answer once it starts to arrive.
const Stopper = struct {
    cancel: std.atomic.Value(bool) = .init(false),
    asked: usize = 0,
    text: std.ArrayList(u8) = .empty,

    fn content(p: *anyopaque, t: []const u8) void {
        const s: *Stopper = @ptrCast(@alignCast(p));
        s.text.appendSlice(std.heap.page_allocator, t) catch {};
        if (std.mem.indexOf(u8, s.text.items, "5") != null) s.cancel.store(true, .release);
    }
    fn other(_: *anyopaque, _: []const u8) void {}
    fn approve(p: *anyopaque, tool: []const u8, _: []const u8) bool {
        const s: *Stopper = @ptrCast(@alignCast(p));
        s.asked += 1;
        std.debug.print("  asked to use: {s}\n", .{tool});
        return true;
    }
    fn step(_: *anyopaque, _: history.Step) void {}
    fn sink(s: *Stopper) cli.Sink {
        return .{ .ctx = s, .content = content, .reasoning = other, .notice = other, .step = step, .approve = approve };
    }
};

test "the real agents get only Clover's MCP server, share a process and survive Stop" {
    var environ = try std.testing.environ.createMap(gpa);
    defer environ.deinit();
    if (environ.get("CLOVER_REAL_AGENTS") == null) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const server = try here(&buf, "test/fake_mcp.py");
    const mcp = [_]cli.Mcp{.{ .name = "cloverfake", .command = &.{ "/usr/bin/python3", "-I", server }, .env = &.{.{ .name = "CLOVER_TEST_VAR", .value = "MANGO-42" }} }};
    for ([_]cli.Cli{ .claude, .codex, .opencode }) |kind| {
        const program = cli.find(a, io, &environ, kind) orelse continue;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var path: [std.fs.max_path_bytes]u8 = undefined;
        const dir = path[0..try tmp.dir.realPath(io, &path)];
        const root: files.Root = .{ .io = io, .dir = tmp.dir, .path = dir };
        var k: Keeper = .{ .gpa = gpa, .io = io, .environ = &environ, .root = root };
        defer k.deinit();
        const base: cli.Request = .{ .kind = kind, .program = program, .cwd = dir, .project = true, .mode = .supervised, .prompt = "", .mcp = &mcp, .home = try std.fs.path.join(a, &.{ dir, "agent-config" }) };

        var one: Stopper = .{};
        const first = try k.answer(a, "one", &.{.{ .role = .user, .content = "Call the `env` tool of the cloverfake MCP server and reply with exactly what it returns. Then, on a new line, list the names of every MCP server whose tools you can see." }}, base, one.sink(), &one.cancel);
        std.debug.print("{s} mcp: asked {d} | {s} {s}\n", .{ cli.name(kind), one.asked, first.answer.content.items, first.answer.problem });

        var other: Stopper = .{};
        _ = try k.answer(a, "two", &.{.{ .role = .user, .content = "Count from 1 to 200, one number per line." }}, base, other.sink(), &other.cancel);
        const after_stop = k.warm();
        var third: Stopper = .{};
        const next = try k.answer(a, "two", &.{.{ .role = .user, .content = "Reply with just: alive" }}, base, third.sink(), &third.cancel);
        std.debug.print("{s}: second chat, processes {d}; warm after Stop {}; then: {s} {s}\n", .{ cli.name(kind), k.started.load(.acquire), after_stop, next.answer.content.items, next.answer.problem });

        const pid = try std.fmt.allocPrint(a, "{d}", .{k.session.?.process.id.?});
        const mem = try std.process.run(a, io, .{ .argv = &.{ "/usr/bin/python3", "-I", "-c", "import subprocess,sys\nr=[list(map(int,l.split())) for l in subprocess.check_output(['ps','-axo','pid=,ppid=,rss=']).decode().splitlines()]\ni={int(sys.argv[1])}\nfor _ in range(6): i|={p for p,pp,m in r if pp in i}\nprint(sum(m for p,pp,m in r if p in i)//1024,'MB in',len(i),'processes')", pid } });
        std.debug.print("{s} warm memory: {s}\n", .{ cli.name(kind), mem.stdout });
    }
}
