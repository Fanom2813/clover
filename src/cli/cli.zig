//! Command-line agents installed on this computer (Claude Code, Codex,
//! opencode), driven in their own line-delimited JSON protocols. `keeper.zig`
//! decides how long a started one stays; none is a server or daemon, and
//! closing its input ends it.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const catalog = @import("../catalog/catalog.zig");
const config = @import("../core/config.zig");
const usage = @import("../core/usage.zig");
const history = @import("../core/history.zig");
const steps = @import("steps.zig");
const claude = @import("claude.zig");
const codex = @import("codex.zig");
const acp = @import("acp.zig");

pub const Cli = catalog.Cli;
pub const Value = std.json.Value;

const windows = builtin.os.tag == .windows;
const max_line = 16 << 20;
/// How long a finished agent has to leave by itself before it is ended.
const exit_grace_ms = 4000;
/// How long an interrupted answer has to end before its process is.
const interrupt_grace_ms = 5000;

pub const Request = struct {
    kind: Cli,
    program: []const u8,
    /// Where it works: the project folder, or an empty directory.
    cwd: []const u8,
    /// False: there is no project, and the agent may only talk.
    project: bool,
    mode: config.Mode = .supervised,
    /// Empty or "default" leaves the agent's own choice.
    model: []const u8 = "",
    effort: []const u8 = "",
    system: []const u8 = "",
    prompt: []const u8,
    /// The MCP servers set up in Clover, the only ones an agent gets.
    mcp: []const Mcp = &.{},
    /// A directory of Clover's that stands in for an agent's own settings.
    home: []const u8 = "",

    pub fn chosenModel(r: Request) []const u8 {
        return if (std.mem.eql(u8, r.model, "default")) "" else r.model;
    }
};

/// One of Clover's MCP servers, its secrets read from the credential store.
pub const Mcp = struct {
    name: []const u8,
    http: bool = false,
    command: []const []const u8 = &.{},
    url: []const u8 = "",
    env: []const Var = &.{},
    token: []const u8 = "",

    pub const Var = struct { name: []const u8, value: []const u8 };
};

/// How an agent reaches the user while it works.
pub const Sink = struct {
    ctx: *anyopaque,
    content: *const fn (*anyopaque, []const u8) void,
    reasoning: *const fn (*anyopaque, []const u8) void,
    notice: *const fn (*anyopaque, []const u8) void,
    /// A step began or ended; the same id comes again with its end.
    step: *const fn (*anyopaque, history.Step) void,
    /// Whether the user lets the agent do what `detail` describes.
    approve: *const fn (*anyopaque, tool: []const u8, detail: []const u8) bool,
};

pub const Answer = struct {
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    /// What it did with its own tools, in order.
    steps: std.ArrayList(history.Step) = .empty,
    tokens_in: ?u64 = null,
    tokens_out: ?u64 = null,
    /// What its plan says has been used, if it said.
    plan: ?usage.Plan = null,
    /// It used a tool, so asking again could do the same thing twice.
    acted: bool = false,
    /// It was refused something it asked to do.
    refused: bool = false,
    /// The agent's own words for why it failed.
    problem: []const u8 = "",
    finished: bool = false,
};

/// One running agent and what its protocol needs. `arena`, `req`, `sink` and
/// `answer` are those of the turn in hand.
pub const Session = struct {
    gpa: std.mem.Allocator,
    /// Lives as long as the answer.
    arena: std.mem.Allocator,
    io: Io,
    req: Request,
    sink: Sink,
    answer: Answer = .{},
    process: std.process.Child,
    reader: Io.File.Reader,
    buffer: [16 * 1024]u8 = undefined,
    /// Reset for every line read.
    line: std.heap.ArenaAllocator,
    /// The agent's own name for the conversation, for resuming it later.
    id_buf: [128]u8 = undefined,
    id_len: usize = 0,
    /// The next request's number (JSON-RPC protocols).
    request: u32 = 0,
    /// Writing to it, which a stop does from another thread.
    sending: Io.Mutex = .init,
    /// The turn being answered (Codex), to interrupt it.
    turn_buf: [64]u8 = undefined,
    turn_len: std.atomic.Value(u32) = .init(0),
    /// The model and permission mode in force, and the model it began with.
    model_buf: [128]u8 = undefined,
    model_len: usize = 0,
    default_model_buf: [128]u8 = undefined,
    default_model_len: usize = 0,
    mode: config.Mode = .supervised,
    /// The instructions have been given in this conversation.
    told: bool = false,

    /// Asks the agent to give up on the answer in hand, and stay.
    pub fn interrupt(s: *Session) void {
        switch (s.req.kind) {
            .claude => s.send(.{ .type = "control_request", .request_id = "stop", .request = .{ .subtype = "interrupt" } }) catch {},
            .codex => {
                const n = s.turn_len.load(.acquire);
                if (n > 0) s.send(.{ .id = 1_000_000, .method = "turn/interrupt", .params = .{ .threadId = s.id(), .turnId = s.turn_buf[0..n] } }) catch {};
            },
            .opencode, .fx => s.send(.{ .jsonrpc = "2.0", .method = "session/cancel", .params = .{ .sessionId = s.id() } }) catch {},
            .none => {},
        }
    }

    pub fn id(s: *const Session) []const u8 {
        return s.id_buf[0..s.id_len];
    }

    pub fn setId(s: *Session, value: []const u8) void {
        if (value.len == 0 or value.len > s.id_buf.len) return;
        @memcpy(s.id_buf[0..value.len], value);
        s.id_len = value.len;
    }

    /// The next message, or null once the agent has closed its output. Lines
    /// that are not JSON (a stray log) are skipped.
    pub fn next(s: *Session) !?Value {
        while (true) {
            _ = s.line.reset(.retain_capacity);
            var out: Io.Writer.Allocating = .init(s.line.allocator());
            _ = s.reader.interface.streamDelimiterLimit(&out.writer, '\n', .limited(max_line)) catch return null;
            _ = s.reader.interface.takeByte() catch return null;
            const v = std.json.parseFromSliceLeaky(Value, s.line.allocator(), out.written(), .{}) catch continue;
            if (v == .object) return v;
        }
    }

    pub fn send(s: *Session, message: anytype) !void {
        const stdin = s.process.stdin orelse return error.Closed;
        const bytes = try std.json.Stringify.valueAlloc(s.gpa, message, .{ .emit_null_optional_fields = false });
        defer s.gpa.free(bytes);
        s.sending.lockUncancelable(s.io);
        defer s.sending.unlock(s.io);
        stdin.writeStreamingAll(s.io, bytes) catch return error.Closed;
        stdin.writeStreamingAll(s.io, "\n") catch return error.Closed;
    }

    pub fn say(s: *Session, text: []const u8) !void {
        if (text.len == 0) return;
        try s.answer.content.appendSlice(s.arena, text);
        s.sink.content(s.sink.ctx, text);
    }

    pub fn think(s: *Session, text: []const u8) !void {
        if (text.len == 0) return;
        try s.answer.reasoning.appendSlice(s.arena, text);
        s.sink.reasoning(s.sink.ctx, text);
    }

    /// Separates one message of the agent from the one before it.
    pub fn paragraph(s: *Session) !void {
        if (s.answer.content.items.len > 0 and !std.mem.endsWith(u8, s.answer.content.items, "\n\n")) try s.say("\n\n");
    }

    pub const begin = steps.begin;
    pub const end = steps.end;

    /// Whether the agent may do something of its own: without a project,
    /// nothing; with one, as the mode says. A tool of one of Clover's MCP
    /// servers (`external`) needs no project.
    pub fn allow(s: *Session, tool: []const u8, detail: []const u8, external: bool) bool {
        const yes = (s.req.project or external) and (s.req.mode == .full_access or s.sink.approve(s.sink.ctx, tool, detail));
        if (!yes) s.answer.refused = true;
        return yes;
    }

    pub fn fail(s: *Session, why: []const u8) !void {
        s.answer.problem = try s.arena.dupe(u8, clip(why, 600));
    }
};

fn clip(text: []const u8, max: usize) []const u8 {
    return @import("../core/util.zig").clip(text, max);
}

/// `v.a.b.c`, or null.
pub fn at(v: Value, path: []const u8) ?Value {
    var cur = v;
    var parts = std.mem.splitScalar(u8, path, '.');
    while (parts.next()) |p| {
        if (cur != .object) return null;
        cur = cur.object.get(p) orelse return null;
    }
    return cur;
}

pub fn str(v: Value, path: []const u8) []const u8 {
    const x = at(v, path) orelse return "";
    return if (x == .string) x.string else "";
}

pub fn int(v: Value, path: []const u8) ?i64 {
    return switch (at(v, path) orelse return null) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e18) @intFromFloat(f) else null,
        else => null,
    };
}

pub fn float(v: Value, path: []const u8) ?f64 {
    return switch (at(v, path) orelse return null) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

pub fn name(kind: Cli) []const u8 {
    return switch (kind) {
        .claude => "Claude Code",
        .codex => "Codex",
        .opencode => "opencode",
        .fx => "fx",
        .none => "",
    };
}

pub fn executable(kind: Cli) []const u8 {
    return switch (kind) {
        .claude => "claude",
        .codex => "codex",
        .opencode => "opencode",
        .fx => "fx",
        .none => "",
    };
}

/// Where such programs are usually put. An app opened from the desktop does
/// not get the shell's PATH, so these are looked in as well.
const usual = [_][]const u8{ ".local/bin", ".opencode/bin", ".bun/bin", ".npm-global/bin", ".volta/bin" };
const system_wide = [_][]const u8{ "/opt/homebrew/bin", "/usr/local/bin" };

/// The agent's program, or null if it is not installed.
pub fn find(a: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map, kind: Cli) ?[]const u8 {
    // Another well-known program is called `fx` (a JSON viewer): only the
    // agent, once set up, has this directory.
    if (kind == .fx) {
        const home = environ.get("HOME") orelse return null;
        const own = std.fs.path.join(a, &.{ home, ".fx" }) catch return null;
        const stat = Io.Dir.cwd().statFile(io, environ.get("FX_HOME") orelse own, .{}) catch return null;
        if (stat.kind != .directory) return null;
    }
    const file = std.mem.concat(a, u8, &.{ executable(kind), if (windows) ".exe" else "" }) catch return null;
    if (environ.get("PATH")) |path| {
        var dirs = std.mem.tokenizeScalar(u8, path, if (windows) ';' else ':');
        while (dirs.next()) |dir| if (present(a, io, &.{ dir, file })) |found| return found;
    }
    if (environ.get("HOME") orelse environ.get("USERPROFILE")) |home| {
        for (usual) |dir| if (present(a, io, &.{ home, dir, file })) |found| return found;
    }
    if (!windows) for (system_wide) |dir| if (present(a, io, &.{ dir, file })) |found| return found;
    return null;
}

fn present(a: std.mem.Allocator, io: Io, parts: []const []const u8) ?[]const u8 {
    const path = std.fs.path.join(a, parts) catch return null;
    if (!std.fs.path.isAbsolute(path)) return null;
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return if (stat.kind == .file) path else null;
}

/// The environment an agent gets: the user's, with its own directory and the
/// usual ones on PATH (a script needs to find its interpreter).
fn environment(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, program: []const u8) !std.process.Environ.Map {
    var env = try environ.clone(gpa);
    errdefer env.deinit();
    if (!windows) {
        var path: std.ArrayList(u8) = .empty;
        defer path.deinit(gpa);
        try path.appendSlice(gpa, environ.get("PATH") orelse "/usr/bin:/bin");
        if (std.fs.path.dirname(program)) |dir| try path.print(gpa, ":{s}", .{dir});
        for (system_wide) |dir| try path.print(gpa, ":{s}", .{dir});
        try env.put("PATH", path.items);
    }
    // Set when Clover itself was started from inside an agent.
    _ = env.swapRemove("CLAUDECODE");
    _ = env.swapRemove("CLAUDE_CODE_ENTRYPOINT");
    return env;
}

/// Ends an agent that is told to stop, or does not leave within `grace_ms`.
const Watch = struct {
    io: Io,
    id: std.process.Child.Id,
    cancel: *std.atomic.Value(bool),
    grace_ms: u32 = 0,
    /// Interrupted before it is ended.
    session: ?*Session = null,
    over: Io.Event = .unset,
    thread: std.Thread = undefined,

    fn begin(w: *Watch) !void {
        w.thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, run, .{w});
    }

    fn finish(w: *Watch) void {
        w.over.set(w.io);
        w.thread.join();
    }

    fn run(w: *Watch) void {
        var left = w.grace_ms;
        const step: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };
        while (true) {
            if (w.over.waitTimeout(w.io, step)) |_| return else |e| if (e != error.Timeout) return;
            if (w.cancel.load(.acquire)) {
                const s = w.session orelse return end(w.id);
                s.interrupt();
                const patience: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(interrupt_grace_ms), .clock = .awake } };
                if (w.over.waitTimeout(w.io, patience)) |_| return else |e| if (e != error.Timeout) return;
                return end(w.id);
            }
            if (w.grace_ms > 0) {
                left -|= 50;
                if (left == 0) return end(w.id);
            }
        }
    }
};

/// The agent and everything it started.
fn end(id: std.process.Child.Id) void {
    if (windows) {
        _ = TerminateProcess(id, 1);
    } else std.posix.kill(-id, .KILL) catch {};
}

extern "kernel32" fn TerminateProcess(h: std.os.windows.HANDLE, code: u32) callconv(.winapi) i32;

/// What keeps an agent from loading the user's own plugins, hooks and
/// skills. (Claude Code's `--safe-mode` does it all.)
const codex_off = [_][]const u8{ "--disable", "apps", "--disable", "plugins", "--disable", "remote_plugin", "--disable", "hooks", "--disable", "skill_mcp_dependency_install", "--disable", "multi_agent", "--disable", "computer_use", "--disable", "browser_use", "-c", "skills.bundled.enabled=false", "-c", "skills.include_instructions=false" };

/// A string as TOML writes it, for `codex -c`.
fn quoted(a: std.mem.Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

/// `codex app-server` with the user's MCP servers switched off by name (there
/// is no switch for all of them) and Clover's added. Secrets travel in the
/// environment, never in the arguments.
fn codexArgv(a: std.mem.Allocator, io: Io, env: *std.process.Environ.Map, req: Request) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(a, req.program);
    try list.appendSlice(a, &codex_off);
    const ask = try std.mem.concat(a, []const u8, &.{ list.items, &.{ "mcp", "list", "--json" } });
    const theirs = try std.process.run(a, io, .{ .argv = ask, .environ_map = env, .stdout_limit = .limited(1 << 20), .stderr_limit = .limited(64 << 10), .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } } });
    // Not knowing what to switch off, nothing is started.
    if (theirs.term != .exited or theirs.term.exited != 0) return error.ServerError;
    const servers = try std.json.parseFromSliceLeaky([]const struct { name: []const u8 }, a, theirs.stdout, .{ .ignore_unknown_fields = true });
    for (servers) |s| try list.appendSlice(a, &.{ "-c", try std.fmt.allocPrint(a, "mcp_servers.{s}.enabled=false", .{s.name}) });
    for (req.mcp, 0..) |m, i| {
        const key = try std.fmt.allocPrint(a, "mcp_servers.clover_{d}", .{i});
        if (m.http) {
            try list.appendSlice(a, &.{ "-c", try std.fmt.allocPrint(a, "{s}.url={s}", .{ key, try quoted(a, m.url) }) });
            if (m.token.len > 0) {
                const variable = try std.fmt.allocPrint(a, "CLOVER_MCP_TOKEN_{d}", .{i});
                try env.put(variable, m.token);
                try list.appendSlice(a, &.{ "-c", try std.fmt.allocPrint(a, "{s}.bearer_token_env_var={s}", .{ key, try quoted(a, variable) }) });
            }
        } else if (m.command.len > 0) {
            try list.appendSlice(a, &.{ "-c", try std.fmt.allocPrint(a, "{s}.command={s}", .{ key, try quoted(a, m.command[0]) }) });
            try list.appendSlice(a, &.{ "-c", try std.fmt.allocPrint(a, "{s}.args={s}", .{ key, try quoted(a, m.command[1..]) }) });
            var names: std.ArrayList([]const u8) = .empty;
            for (m.env) |v| {
                try env.put(v.name, v.value);
                try names.append(a, v.name);
            }
            try list.appendSlice(a, &.{ "-c", try std.fmt.allocPrint(a, "{s}.env_vars={s}", .{ key, try quoted(a, names.items) }) });
        }
    }
    try list.append(a, "app-server");
    return list.items;
}

/// opencode reads its settings, plugins, skills and MCP servers from the
/// configuration directory: it is given an empty one of Clover's.
fn isolateOpencode(io: Io, env: *std.process.Environ.Map, home: []const u8) !void {
    if (home.len == 0) return error.BadRequest;
    Io.Dir.cwd().createDirPath(io, home) catch {};
    try env.put("XDG_CONFIG_HOME", home);
    for ([_][]const u8{ "OPENCODE_DISABLE_PROJECT_CONFIG", "OPENCODE_DISABLE_CLAUDE_CODE", "OPENCODE_DISABLE_CLAUDE_CODE_SKILLS" }) |variable| try env.put(variable, "1");
}

/// fx loads skills from the user's home. It is given an empty one, with its
/// own settings directory left where it is so that it stays signed in.
fn isolateFx(a: std.mem.Allocator, io: Io, env: *std.process.Environ.Map, home: []const u8) !void {
    if (home.len == 0) return error.BadRequest;
    const empty = try std.fs.path.join(a, &.{ home, "fx-home" });
    Io.Dir.cwd().createDirPath(io, empty) catch {};
    const theirs = env.get("HOME") orelse return;
    if (env.get("FX_HOME") == null) try env.put("FX_HOME", try std.fs.path.join(a, &.{ theirs, ".fx" }));
    // macOS finds the login keychain under HOME: a link, not a copy.
    if (builtin.os.tag == .macos) {
        const library = try std.fs.path.join(a, &.{ empty, "Library" });
        Io.Dir.cwd().createDirPath(io, library) catch {};
        Io.Dir.cwd().symLink(io, try std.fs.path.join(a, &.{ theirs, "Library", "Keychains" }), try std.fs.path.join(a, &.{ library, "Keychains" }), .{}) catch {};
    }
    try env.put("HOME", empty);
    try env.put("FX_AUTO_UPGRADE", "0");
}

/// Starts the program and does its handshake, taking up the conversation
/// `resume_id` if one is given. `error.NotResumed` if it would not.
pub fn start(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map, req: Request, sink: Sink, resume_id: []const u8, cancel: *std.atomic.Value(bool)) !*Session {
    var env = try environment(gpa, environ, req.program);
    defer env.deinit();
    if (req.kind == .opencode) {
        try isolateOpencode(io, &env, req.home);
        try env.put("OPENCODE_CONFIG_CONTENT", try acp.permissions(arena, req));
    }
    if (req.kind == .fx) try isolateFx(arena, io, &env, req.home);
    const argv: []const []const u8 = switch (req.kind) {
        .claude => try claude.argv(arena, &env, req, resume_id),
        .codex => try codexArgv(arena, io, &env, req),
        .opencode, .fx => &.{ req.program, "acp" },
        .none => return error.BadRequest,
    };
    const s = try gpa.create(Session);
    errdefer gpa.destroy(s);
    s.* = .{ .gpa = gpa, .arena = arena, .io = io, .req = req, .sink = sink, .process = undefined, .reader = undefined, .line = .init(gpa), .mode = req.mode };
    setModel(s, req.chosenModel());
    errdefer s.line.deinit();
    s.process = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = req.cwd },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        // Their logs may name tokens: not kept.
        .stderr = .ignore,
        // Its own group, so stopping it stops what it started.
        .pgid = if (windows) null else 0,
        .create_no_window = true,
    });
    errdefer s.process.kill(io);
    s.reader = s.process.stdout.?.readerStreaming(io, &s.buffer);

    var watch: Watch = .{ .io = io, .id = s.process.id.?, .cancel = cancel };
    try watch.begin();
    defer watch.finish();
    switch (req.kind) {
        .claude => s.setId(resume_id),
        .codex => {
            try codex.hello(s);
            try codex.conversation(s, resume_id);
        },
        .opencode, .fx => {
            try acp.hello(s);
            try acp.conversation(s, resume_id);
        },
        .none => unreachable,
    }
    return s;
}

pub fn setModel(s: *Session, model: []const u8) void {
    s.model_len = @min(model.len, s.model_buf.len);
    @memcpy(s.model_buf[0..s.model_len], model[0..s.model_len]);
}

/// Leaves the conversation in hand for another, in the same process. Claude
/// Code holds one conversation, so it cannot.
pub fn switchTo(s: *Session, arena: std.mem.Allocator, req: Request, sink: Sink, resume_id: []const u8, cancel: *std.atomic.Value(bool)) !void {
    s.arena = arena;
    s.req = req;
    s.sink = sink;
    s.answer = .{};
    var watch: Watch = .{ .io = s.io, .id = s.process.id.?, .cancel = cancel };
    try watch.begin();
    defer watch.finish();
    switch (req.kind) {
        .codex => try codex.conversation(s, resume_id),
        .opencode, .fx => try acp.conversation(s, resume_id),
        else => return error.NotResumed,
    }
}

/// One prompt and its answer, which lives in `arena`. The agent stays running
/// if `cancel` is set
/// it is interrupted, and ended only if it does not give up.
pub fn turn(s: *Session, arena: std.mem.Allocator, req: Request, sink: Sink, cancel: *std.atomic.Value(bool)) !Answer {
    s.arena = arena;
    s.req = req;
    s.sink = sink;
    s.answer = .{};
    s.turn_len.store(0, .release);
    if (req.kind == .claude) try claude.settle(s);
    var watch: Watch = .{ .io = s.io, .id = s.process.id.?, .cancel = cancel, .session = s };
    try watch.begin();
    const result = switch (req.kind) {
        .claude => claude.turn(s),
        .codex => codex.turn(s),
        .opencode, .fx => acp.turn(s),
        .none => error.BadRequest,
    };
    watch.finish();
    if (cancel.load(.acquire)) {
        s.answer.problem = "";
        return s.answer;
    }
    result catch |e| if (s.answer.problem.len == 0 and e != error.Closed) return e;
    if (!s.answer.finished and s.answer.problem.len == 0)
        s.answer.problem = "it ended before the answer did (is it signed in? try it in a terminal)";
    return s.answer;
}

/// Closing its input asks it to leave; one that will not is ended.
pub fn close(s: *Session) void {
    const io = s.io;
    var never: std.atomic.Value(bool) = .init(false);
    var watch: Watch = .{ .io = io, .id = s.process.id.?, .cancel = &never, .grace_ms = exit_grace_ms };
    const watched = if (watch.begin()) |_| true else |_| false;
    if (!watched) end(s.process.id.?);
    if (s.process.stdin) |stdin| stdin.close(io);
    s.process.stdin = null;
    _ = s.reader.interface.discardRemaining() catch {};
    if (watched) watch.finish();
    _ = s.process.wait(io) catch {};
    s.line.deinit();
    s.gpa.destroy(s);
}

/// The models an installed agent offers, one id each.
pub fn models(arena: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map, kind: Cli, program: []const u8, home: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, "default");
    // Claude Code has no command that lists them; its aliases follow the
    // newest of each family.
    if (kind == .claude) {
        try out.appendSlice(arena, &.{ "sonnet", "opus", "haiku" });
        return out.items;
    }
    var env = try environment(arena, environ, program);
    // The same settings it will answer with, so the same models.
    if (kind == .opencode) try isolateOpencode(io, &env, home);
    if (kind == .fx) try isolateFx(arena, io, &env, home);
    const command: []const []const u8 = switch (kind) {
        .codex => &.{ program, "debug", "models" },
        .fx => &.{ program, "models", "--json" },
        else => &.{ program, "models", "--standalone" },
    };
    const r = try std.process.run(arena, io, .{
        .argv = command,
        .environ_map = &env,
        .stdout_limit = .limited(4 << 20),
        .stderr_limit = .limited(1 << 20),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
    });
    if (r.term != .exited or r.term.exited != 0) return error.ServerError;
    if (kind == .codex) {
        const Model = struct { slug: []const u8, visibility: []const u8 = "list" };
        const list = try std.json.parseFromSliceLeaky(struct { models: []const Model }, arena, r.stdout, .{ .ignore_unknown_fields = true });
        for (list.models) |m| if (std.mem.eql(u8, m.visibility, "list")) try out.append(arena, m.slug);
    } else if (kind == .fx) {
        const list = try std.json.parseFromSliceLeaky(struct { ids: []const []const u8 }, arena, r.stdout, .{ .ignore_unknown_fields = true });
        try out.appendSlice(arena, list.ids);
    } else {
        var lines = std.mem.tokenizeAny(u8, r.stdout, "\r\n");
        while (lines.next()) |l| if (std.mem.indexOfScalar(u8, l, '/') != null and std.mem.indexOfScalar(u8, l, ' ') == null) try out.append(arena, l);
    }
    return out.items;
}
