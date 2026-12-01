//! How long an agent stays. One process at most, whatever the number of
//! chats: kept while in use, closed after being idle. Codex and opencode
//! change conversation inside it; Claude Code holds one, so another chat is
//! another process. An agent's own session is resumed, and it is sent only
//! what it has not seen.
const std = @import("std");
const Io = std.Io;
const cli = @import("cli.zig");
const transcript = @import("transcript.zig");
const files = @import("../core/files.zig");
const util = @import("../core/util.zig");
const history = @import("../core/history.zig");

pub const default_idle_ms = 2 * 60 * 1000;

/// An agent's session for one chat, kept on disk.
const Record = struct {
    kind: cli.Cli,
    id: []const u8,
    /// A session belongs to the directory it was begun in.
    cwd: []const u8,
    /// How many of the chat's messages it has seen, and what they were.
    seen: usize,
    hash: u64,
};

pub const Outcome = struct {
    answer: cli.Answer,
    /// What was sent, for estimating tokens.
    prompt_len: usize,
    pictures_left_out: bool,
    /// The agent continued its own session.
    resumed: bool,
};

pub const Keeper = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    /// Where sessions are remembered.
    root: files.Root,
    idle_ms: u32 = default_idle_ms,

    session: ?*cli.Session = null,
    /// What the running process was started for, and the chat it is on.
    key: u64 = 0,
    chat: u64 = 0,
    reaper: ?std.Thread = null,
    wake: Io.Event = .unset,
    /// Why the reaper was woken: the process is wanted again.
    wanted: std.atomic.Value(bool) = .init(false),
    busy: std.atomic.Value(bool) = .init(false),
    /// Asked to close while answering.
    drop_after: std.atomic.Value(bool) = .init(false),
    /// Processes started, for tests and for showing.
    started: std.atomic.Value(u32) = .init(0),
    /// Of those, the ones that took up an agent's own session.
    resumes: std.atomic.Value(u32) = .init(0),

    pub fn deinit(k: *Keeper) void {
        k.drop();
        if (k.reaper) |t| t.join();
        k.reaper = null;
        if (k.session) |s| cli.close(s);
        k.session = null;
    }

    /// Closes the agent now, without waiting for it.
    pub fn drop(k: *Keeper) void {
        if (k.busy.load(.acquire)) return k.drop_after.store(true, .release);
        k.wake.set(k.io);
    }

    /// Whether a process is being kept.
    pub fn warm(k: *Keeper) bool {
        return k.session != null;
    }

    /// Forgets a deleted chat's sessions.
    pub fn forget(k: *Keeper, chat: []const u8) void {
        var buf: [128]u8 = undefined;
        k.root.delete(path(&buf, chat) catch return);
    }

    /// One answer to `messages`. Everything returned lives in `arena`.
    pub fn answer(k: *Keeper, arena: std.mem.Allocator, chat: []const u8, messages: []const history.Message, base: cli.Request, sink: cli.Sink, cancel: *std.atomic.Value(bool)) !Outcome {
        k.takeBack();
        k.busy.store(true, .release);
        defer k.release();

        const records = k.load(arena, chat);
        const record: ?Record = for (records) |r| {
            if (r.kind == base.kind and std.mem.eql(u8, r.cwd, base.cwd) and r.seen < messages.len and r.hash == digest(messages[0..r.seen])) break r;
        } else null;

        // A process started for something else cannot serve this.
        const key = keyOf(chat, base);
        const here = std.hash.Wyhash.hash(0, chat);
        if (k.session != null and k.key != key) k.end();

        var resume_id: []const u8 = if (record) |r| r.id else "";
        // A warm process may have died since; a resume may be refused. Either
        // is tried once more, as long as nothing was shown or done.
        var again = true;
        while (true) {
            const resumed = resume_id.len > 0;
            var pictures = false;
            var req = base;
            req.prompt = try transcript.build(arena, if (resumed) messages[record.?.seen..] else messages, resumed, &pictures);
            const was_warm = k.session != null;
            if (k.session == null) {
                k.session = cli.start(k.gpa, arena, k.io, k.environ, req, sink, resume_id, cancel) catch |e| {
                    if (e != error.NotResumed or !again or cancel.load(.acquire)) return e;
                    again = false;
                    resume_id = "";
                    continue;
                };
                k.key = key;
                _ = k.started.fetchAdd(1, .acq_rel);
            }
            const s = k.session.?;
            // Another chat, or a history it has not followed.
            if (was_warm and (k.chat != here or record == null or !std.mem.eql(u8, s.id(), resume_id))) {
                cli.switchTo(s, arena, req, sink, resume_id, cancel) catch |e| {
                    k.end();
                    if (!again or cancel.load(.acquire)) return e;
                    again = false;
                    if (e == error.NotResumed) resume_id = "";
                    continue;
                };
            }
            k.chat = here;
            const got = cli.turn(s, arena, req, sink, cancel) catch |e| {
                k.end();
                return e;
            };
            const nothing = got.content.items.len == 0 and !got.acted;
            const failed = got.problem.len > 0;
            if (failed and nothing and again and !cancel.load(.acquire) and (was_warm or (resumed and lost(got.problem)))) {
                again = false;
                if (!was_warm) resume_id = "";
                k.end();
                continue;
            }
            if (cancel.load(.acquire)) {
                // Interrupted, it stays; one that had to be killed does not.
                if (!got.finished) k.end();
            } else if (failed) {
                k.end();
            } else if (s.id().len > 0) {
                const said: history.Message = .{ .role = .assistant, .content = got.content.items };
                const all = try std.mem.concat(arena, history.Message, &.{ messages, &.{said} });
                k.save(arena, chat, records, .{ .kind = base.kind, .id = s.id(), .cwd = base.cwd, .seen = all.len, .hash = digest(all) });
            }
            if (resumed and !was_warm and !failed) _ = k.resumes.fetchAdd(1, .acq_rel);
            return .{ .answer = got, .prompt_len = req.prompt.len, .pictures_left_out = pictures, .resumed = resumed };
        }
    }

    /// Restarts the idle clock after `idle_ms` was changed.
    pub fn takeBackForTest(k: *Keeper) void {
        k.takeBack();
        k.release();
    }

    fn end(k: *Keeper) void {
        if (k.session) |s| cli.close(s);
        k.session = null;
    }

    /// Stops the idle clock so the process can be used (or is already gone).
    fn takeBack(k: *Keeper) void {
        const t = k.reaper orelse return;
        k.wanted.store(true, .release);
        k.wake.set(k.io);
        t.join();
        k.reaper = null;
        k.wanted.store(false, .release);
        k.wake.reset();
    }

    /// Starts the idle clock.
    fn release(k: *Keeper) void {
        k.busy.store(false, .release);
        const now = k.drop_after.swap(false, .acq_rel);
        if (k.session == null) return;
        if (now) return k.end();
        k.reaper = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, reap, .{k}) catch return k.end();
    }

    fn reap(k: *Keeper) void {
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(k.idle_ms), .clock = .awake } };
        k.wake.waitTimeout(k.io, timeout) catch {};
        if (!k.wanted.load(.acquire)) k.end();
    }

    fn path(buf: []u8, chat: []const u8) ![]const u8 {
        if (!util.isSafeName(chat)) return error.BadId;
        return std.fmt.bufPrint(buf, "agents/{s}.json", .{chat});
    }

    fn load(k: *Keeper, arena: std.mem.Allocator, chat: []const u8) []const Record {
        var buf: [128]u8 = undefined;
        const bytes = (k.root.read(arena, path(&buf, chat) catch return &.{}, 64 * 1024) catch return &.{}) orelse return &.{};
        return util.fromJson([]const Record, arena, bytes) catch &.{};
    }

    fn save(k: *Keeper, arena: std.mem.Allocator, chat: []const u8, old: []const Record, new: Record) void {
        var buf: [128]u8 = undefined;
        const name = path(&buf, chat) catch return;
        var list: std.ArrayList(Record) = .empty;
        for (old) |r| if (r.kind != new.kind) list.append(arena, r) catch return;
        list.append(arena, new) catch return;
        const bytes = util.toJson(arena, list.items) catch return;
        k.root.write(name, bytes) catch {};
    }
};

/// Whether a failure means the session it was to continue is not there.
fn lost(problem: []const u8) bool {
    for ([_][]const u8{ "no conversation found", "session not found", "thread not found", "ended before the answer" }) |w|
        if (std.ascii.findIgnoreCase(problem, w) != null) return true;
    return false;
}

/// What was said, so that an edited or cut conversation is noticed.
fn digest(messages: []const history.Message) u64 {
    var h = std.hash.Wyhash.init(0);
    for (messages) |m| {
        h.update(@tagName(m.role));
        h.update(std.mem.asBytes(&m.content.len));
        h.update(m.content);
    }
    return h.final();
}

/// What a process cannot change once started.
fn keyOf(chat: []const u8, r: cli.Request) u64 {
    var h = std.hash.Wyhash.init(0);
    const add = struct {
        fn add(hash: *std.hash.Wyhash, part: []const u8) void {
            hash.update(std.mem.asBytes(&part.len));
            hash.update(part);
        }
    }.add;
    add(&h, @tagName(r.kind));
    add(&h, r.program);
    for (r.mcp) |m| {
        add(&h, m.name);
        add(&h, m.url);
        add(&h, m.token);
        for (m.command) |c| add(&h, c);
        for (m.env) |v| add(&h, v.value);
    }
    // Claude Code takes these on its command line, and holds one conversation.
    if (r.kind == .claude) for ([_][]const u8{ chat, r.cwd, r.effort, r.system, if (r.project) "p" else "" }) |part| add(&h, part);
    return h.final();
}
