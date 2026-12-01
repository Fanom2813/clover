//! The commands the model runs. Each is a process group read by its own
//! thread; the turn waits on one, or leaves it running in the background.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const windows = builtin.os.tag == .windows;

/// The most recent output kept per command; older bytes are dropped.
pub const output_max = 32 * 1024;
pub const max_running = 8;
/// Finished background commands kept for the model and the user to read.
const max_finished = 8;

/// The end of what a command wrote, as plain UTF-8.
const Tail = struct {
    bytes: std.ArrayList(u8) = .empty,
    dropped: u64 = 0,

    fn append(t: *Tail, gpa: std.mem.Allocator, new: []const u8) void {
        t.bytes.appendSlice(gpa, new) catch return;
        // Trimmed in halves, so a chatty command is not shifted per read.
        if (t.bytes.items.len <= output_max * 2) return;
        const cut = t.bytes.items.len - output_max;
        std.mem.copyForwards(u8, t.bytes.items[0..output_max], t.bytes.items[cut..]);
        t.bytes.shrinkRetainingCapacity(output_max);
        t.dropped += cut;
    }

    fn copy(t: *const Tail, a: std.mem.Allocator, max: usize) ![]u8 {
        const all = t.bytes.items;
        const from = all.len -| max;
        const lost = t.dropped + from;
        var out: std.ArrayList(u8) = .empty;
        if (lost > 0) try out.print(a, "[{d} earlier bytes not shown]\n", .{lost});
        try appendClean(a, &out, all[from..]);
        return out.toOwnedSlice(a);
    }
};

/// Bytes as text: terminal escapes and carriage returns removed, and anything
/// that is not UTF-8 replaced, so it can go into JSON and onto the screen.
pub fn appendClean(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (ch == 0x1b) {
            i += 1;
            if (i < s.len and s[i] == '[') {
                i += 1;
                while (i < s.len and (s[i] < 0x40 or s[i] > 0x7e)) i += 1;
            }
            i += 1;
            continue;
        }
        if (ch < 0x80) {
            if (ch >= 0x20 or ch == '\n' or ch == '\t') try out.append(a, ch);
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(ch) catch 0;
        if (n > 0 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i..][0..n])) {
            try out.appendSlice(a, s[i..][0..n]);
            i += n;
        } else {
            try out.append(a, '?');
            i += 1;
        }
    }
}

pub const State = enum { running, exited, killed };

const Task = struct {
    owner: *Shells,
    id: u32,
    command: []u8,
    process: std.process.Child,
    /// Kept apart: `wait` clears the one in `process` from the reader.
    pid: std.process.Child.Id,
    thread: std.Thread = undefined,
    tail: Tail = .{},
    state: State = .running,
    code: u32 = 0,
    stopping: bool = false,
    background: bool,
};

/// A copy of one command's state, safe to use without the lock.
pub const Info = struct {
    id: u32,
    command: []const u8,
    state: State,
    code: u32,
    background: bool,
    output: []const u8,
};

pub const Shells = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    mutex: Io.Mutex = .init,
    tasks: std.ArrayList(*Task) = .empty,
    next: u32 = 1,
    /// Set while a change is waiting to be seen, so a chatty command wakes
    /// the interface once per redraw and not once per read.
    dirty: std.atomic.Value(bool) = .init(false),
    changed: *const fn (*anyopaque) void = ignore,
    changed_ctx: *anyopaque = undefined,

    fn ignore(_: *anyopaque) void {}

    /// Kills whatever is still running.
    pub fn deinit(s: *Shells) void {
        s.changed = ignore;
        s.mutex.lockUncancelable(s.io);
        for (s.tasks.items) |t| signal(t);
        s.mutex.unlock(s.io);
        for (s.tasks.items) |t| s.free(t);
        s.tasks.deinit(s.gpa);
    }

    fn free(s: *Shells, t: *Task) void {
        t.thread.join();
        t.tail.bytes.deinit(s.gpa);
        s.gpa.free(t.command);
        s.gpa.destroy(t);
    }

    fn find(s: *Shells, id: u32) ?*Task {
        for (s.tasks.items) |t| if (t.id == id) return t;
        return null;
    }

    fn shell(s: *Shells) []const u8 {
        const own = s.environ.get("SHELL") orelse return "/bin/sh";
        const name = std.fs.path.basename(own);
        // Only shells that read the same language.
        for ([_][]const u8{ "bash", "zsh", "sh" }) |ok| if (std.mem.eql(u8, name, ok)) return own;
        return "/bin/sh";
    }

    pub fn start(s: *Shells, command: []const u8, cwd: []const u8, background: bool) !u32 {
        var running: usize = 0;
        {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            for (s.tasks.items) |t| running += @intFromBool(t.state == .running);
        }
        if (running >= max_running) return error.TooManyCommands;
        s.prune();

        var env = try s.environ.clone(s.gpa);
        defer env.deinit();
        // No pager or colour: nobody is at a terminal to answer.
        try env.put("TERM", "dumb");
        try env.put("PAGER", "cat");
        try env.put("GIT_PAGER", "cat");
        try env.put("GIT_TERMINAL_PROMPT", "0");

        // One pipe for both streams keeps their order.
        const joined: ?[]u8 = if (windows) null else try std.mem.concat(s.gpa, u8, &.{ "exec 2>&1\n", command });
        defer if (joined) |j| s.gpa.free(j);
        const argv: []const []const u8 = if (windows)
            &.{ "cmd.exe", "/d", "/s", "/c", command }
        else
            &.{ s.shell(), "-lc", joined.? };

        const t = try s.gpa.create(Task);
        errdefer s.gpa.destroy(t);
        const kept = try s.gpa.dupe(u8, command);
        errdefer s.gpa.free(kept);
        t.* = .{ .owner = s, .id = s.next, .command = kept, .process = undefined, .pid = undefined, .background = background };
        t.process = try std.process.spawn(s.io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = if (windows) .ignore else .inherit,
            // Its own group, so stopping it stops what it started.
            .pgid = if (windows) null else 0,
            .create_no_window = true,
        });
        errdefer t.process.kill(s.io);
        t.pid = t.process.id.?;
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        try s.tasks.ensureUnusedCapacity(s.gpa, 1);
        t.thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, read, .{t});
        s.tasks.appendAssumeCapacity(t);
        s.next += 1;
        return t.id;
    }

    fn read(t: *Task) void {
        const s = t.owner;
        var buf: [4096]u8 = undefined;
        const pipe = t.process.stdout.?;
        while (true) {
            const n = pipe.readStreaming(s.io, &.{&buf}) catch break;
            if (n == 0) break;
            s.mutex.lockUncancelable(s.io);
            t.tail.append(s.gpa, buf[0..n]);
            s.mutex.unlock(s.io);
            s.notify();
        }
        const term = t.process.wait(s.io) catch null;
        s.mutex.lockUncancelable(s.io);
        t.state = .exited;
        if (term) |x| switch (x) {
            .exited => |code| t.code = code,
            else => t.state = .killed,
        };
        if (t.stopping) t.state = .killed;
        s.mutex.unlock(s.io);
        s.notify();
    }

    fn notify(s: *Shells) void {
        if (!s.dirty.swap(true, .acq_rel)) s.changed(s.changed_ctx);
    }

    /// With the lock held.
    fn signal(t: *Task) void {
        if (t.state != .running) return;
        t.stopping = true;
        if (windows) {
            _ = TerminateProcess(t.pid, 1);
        } else std.posix.kill(-t.pid, .KILL) catch {};
    }

    extern "kernel32" fn TerminateProcess(h: std.os.windows.HANDLE, code: u32) callconv(.winapi) i32;

    pub fn stop(s: *Shells, id: u32) bool {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        signal(s.find(id) orelse return false);
        return true;
    }

    /// Waits up to `ms` for the command to end. True once it has, or is gone.
    /// Looked up each time: a finished one may be dismissed meanwhile.
    pub fn wait(s: *Shells, id: u32, ms: u32) bool {
        var left = ms;
        while (true) {
            s.mutex.lockUncancelable(s.io);
            const over = if (s.find(id)) |t| t.state != .running else true;
            s.mutex.unlock(s.io);
            if (over or left == 0) return over;
            const step = @min(left, 20);
            std.Io.sleep(s.io, .fromMilliseconds(step), .awake) catch return false;
            left -= step;
        }
    }

    /// Leaves a command running without anything waiting for it.
    pub fn detach(s: *Shells, id: u32) void {
        s.mutex.lockUncancelable(s.io);
        if (s.find(id)) |t| t.background = true;
        s.mutex.unlock(s.io);
        s.notify();
    }

    /// Forgets a finished command.
    pub fn remove(s: *Shells, id: u32) void {
        s.mutex.lockUncancelable(s.io);
        const t: ?*Task = for (s.tasks.items, 0..) |t, i| {
            if (t.id == id and t.state != .running) break s.tasks.orderedRemove(i);
        } else null;
        s.mutex.unlock(s.io);
        if (t) |done| s.free(done);
    }

    fn prune(s: *Shells) void {
        while (true) {
            var oldest: u32 = 0;
            var done: usize = 0;
            s.mutex.lockUncancelable(s.io);
            for (s.tasks.items) |t| if (t.state != .running and t.background) {
                if (done == 0) oldest = t.id;
                done += 1;
            };
            s.mutex.unlock(s.io);
            if (done <= max_finished) return;
            s.remove(oldest);
        }
    }

    fn infoOf(a: std.mem.Allocator, t: *const Task, max: usize) !Info {
        return .{ .id = t.id, .command = try a.dupe(u8, t.command), .state = t.state, .code = t.code, .background = t.background, .output = try t.tail.copy(a, max) };
    }

    pub fn info(s: *Shells, a: std.mem.Allocator, id: u32, max: usize) !?Info {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return try infoOf(a, s.find(id) orelse return null, max);
    }

    /// Every command held, oldest first, each with the end of its output.
    pub fn list(s: *Shells, a: std.mem.Allocator, max: usize) ![]Info {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const out = try a.alloc(Info, s.tasks.items.len);
        for (s.tasks.items, out) |t, *o| o.* = try infoOf(a, t, max);
        return out;
    }

    pub fn count(s: *Shells) usize {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.tasks.items.len;
    }
};

fn testShells(environ: *const std.process.Environ.Map) Shells {
    return .{ .gpa = std.testing.allocator, .io = std.testing.io, .environ = environ };
}

test "a command's output and exit code are kept, escapes removed" {
    if (windows) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var s = testShells(&environ);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const id = try s.start("printf 'a\\033[31mb\\377\\n'; echo err >&2; exit 3", "/", false);
    while (!s.wait(id, 100)) {}
    const i = (try s.info(arena.allocator(), id, output_max)).?;
    try std.testing.expectEqual(State.exited, i.state);
    try std.testing.expectEqual(3, i.code);
    try std.testing.expectEqualStrings("ab?\nerr\n", i.output);
}

test "stopping a command stops what it started, and long output keeps its end" {
    if (windows) return error.SkipZigTest;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var s = testShells(&environ);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // The child holds the pipe: only killing the group ends the read.
    const slow = try s.start("sleep 30 & wait", "/", true);
    try std.testing.expect(!s.wait(slow, 50));
    try std.testing.expect(s.stop(slow));
    try std.testing.expect(s.wait(slow, 5000));
    try std.testing.expectEqual(State.killed, (try s.info(arena.allocator(), slow, 100)).?.state);

    const loud = try s.start("i=0; while [ $i -lt 20000 ]; do echo line$i; i=$((i+1)); done", "/", false);
    while (!s.wait(loud, 100)) {}
    const i = (try s.info(arena.allocator(), loud, output_max)).?;
    try std.testing.expect(i.output.len <= output_max + 64);
    try std.testing.expect(std.mem.startsWith(u8, i.output, "["));
    try std.testing.expect(std.mem.endsWith(u8, i.output, "line19999\n"));
    s.remove(loud);
    try std.testing.expectEqual(1, s.count());
}
