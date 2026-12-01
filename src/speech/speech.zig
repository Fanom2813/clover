//! Voice input: what is installed, the download under way, the recording,
//! and the worker process that turns it into text.
const std = @import("std");
const files = @import("../core/files.zig");
const stdio = @import("../mcp/stdio.zig");
const catalog = @import("catalog.zig");
const download = @import("download.zig");
const record = @import("record.zig");
const worker = @import("worker.zig");
const system = @import("system.zig");
const online = @import("online.zig");
const secrets = @import("../core/secrets.zig");
const util = @import("../core/util.zig");

/// The worker, and the model's memory, go after this long unused.
const idle_seconds = "1800";

/// What turns a recording into text.
pub const Source = union(enum) {
    system,
    online: struct { url: []const u8, model: []const u8 },
    local: *const catalog.Model,
};

/// How long the system's recogniser may take before it is given up on.
pub const listen_timeout_s = 60;

pub const Speech = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    root: files.Root,
    /// Wakes the interface from another thread.
    wake: *const fn (*anyopaque) void,
    wake_ctx: *anyopaque,

    /// The model being downloaded, and how far it is.
    getting: ?*const catalog.Model = null,
    progress: download.Progress = .{},
    total: u64 = 0,
    download_thread: ?std.Thread = null,
    download_done: std.atomic.Value(bool) = .init(false),
    download_error: ?download.Error = null,

    recorder: ?record.Recorder = null,
    /// When the recording began (ms), for the view's look at its time limit.
    recording_since_ms: i64 = 0,
    transcribe_thread: ?std.Thread = null,
    transcribe_done: std.atomic.Value(bool) = .init(false),
    /// What the last transcription gave, in `result_arena`.
    result: worker.Reply = .{},
    result_arena: std.heap.ArenaAllocator,

    child: ?*stdio.Child = null,
    child_model: ?*const catalog.Model = null,
    quitting: std.atomic.Value(bool) = .init(false),
    /// The system's recogniser is working on the recording.
    listening: bool = false,
    listening_since: i64 = 0,
    /// Set when the last system recognition sent the audio to Apple.
    left_computer: bool = false,

    /// Which models are on disk, asked once and after changes.
    have: [catalog.models.len]?bool = @splat(null),

    pub fn init(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, root: files.Root, wake: *const fn (*anyopaque) void, wake_ctx: *anyopaque) Speech {
        return .{ .gpa = gpa, .io = io, .environ = environ, .root = root, .wake = wake, .wake_ctx = wake_ctx, .result_arena = .init(gpa) };
    }

    /// On quit: everything stops, and the worker goes with Clover.
    pub fn deinit(s: *Speech) void {
        s.quitting.store(true, .release);
        s.progress.cancel.store(true, .release);
        if (s.download_thread) |t| t.join();
        if (s.recorder) |r| r.stop();
        // A transcription in hand is not waited for beyond its process.
        if (s.transcribe_thread) |t| {
            if (s.child) |ch| ch.terminate();
            t.join();
        }
        s.endWorker();
        if (s.listening) system.cancel();
        s.root.delete("speech/recording.wav");
        s.result_arena.deinit();
    }

    fn endWorker(s: *Speech) void {
        if (s.child) |ch| ch.close();
        s.child = null;
        s.child_model = null;
    }

    pub fn busy(s: *const Speech) bool {
        return s.transcribe_thread != null or s.listening;
    }

    fn present(s: *Speech, comptime fmt: []const u8, args: anytype) bool {
        var buf: [256]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, fmt, args) catch return false;
        s.root.dir.access(s.io, p, .{}) catch return false;
        return true;
    }

    /// Whether the model and the engine are both in place.
    pub fn ready(s: *Speech, m: *const catalog.Model) bool {
        const i = (@intFromPtr(m) - @intFromPtr(&catalog.models)) / @sizeOf(catalog.Model);
        if (s.have[i]) |v| return v;
        var all = true;
        for (catalog.engine_files) |f| all = all and s.present("speech/engine/{s}", .{f});
        for (catalog.installed(m)) |f| all = all and s.present("speech/{s}/{s}", .{ m.id, f });
        s.have[i] = all;
        return all;
    }

    /// Bytes still to fetch for `m`, engine included if it is not there.
    pub fn downloadSize(s: *Speech, m: *const catalog.Model) u64 {
        var n: u64 = 0;
        for (m.files) |f| n += f.size;
        const e = catalog.engine orelse return n;
        for (catalog.engine_files) |f| if (!s.present("speech/engine/{s}", .{f})) return n + e.size;
        return n;
    }

    /// Starts or resumes fetching `m` (and the engine, once).
    pub fn get(s: *Speech, m: *const catalog.Model) !void {
        if (s.download_thread != null or catalog.engine == null) return;
        s.getting = m;
        s.total = s.downloadSize(m);
        s.download_error = null;
        s.progress.done.store(0, .release);
        s.progress.cancel.store(false, .release);
        s.download_done.store(false, .release);
        s.download_thread = try std.Thread.spawn(.{}, downloadMain, .{ s, m, s.total });
    }

    pub fn pause(s: *Speech) void {
        s.progress.cancel.store(true, .release);
    }

    fn downloadMain(s: *Speech, m: *const catalog.Model, total: u64) void {
        s.install(m, total) catch |e| {
            s.download_error = e;
        };
        s.download_done.store(true, .release);
        s.wake(s.wake_ctx);
    }

    fn install(s: *Speech, m: *const catalog.Model, total: u64) download.Error!void {
        var base: u64 = 0;
        var model_bytes: u64 = 0;
        for (m.files) |f| model_bytes += f.size;
        if (total > model_bytes) {
            const e = catalog.engine.?;
            try s.place("engine", e, base);
            base += e.size;
        }
        for (m.files) |f| {
            try s.place(m.id, f, base);
            base += f.size;
        }
    }

    /// Downloads one file into `speech/<folder>`, unpacking an archive.
    fn place(s: *Speech, folder: []const u8, f: catalog.File, base: u64) download.Error!void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const rel = try std.fmt.allocPrint(a, "speech/{s}", .{folder});
        var dir = s.root.dir.createDirPathOpen(s.io, rel, .{}) catch return error.Disk;
        defer dir.close(s.io);
        try download.fetch(s.gpa, s.io, dir, f.url, f.name, f.size, f.sha256, base, &s.progress);
        if (f.take.len == 0) return;

        // Unpacked aside with the system's tar; only what is named is kept.
        const tmp = try std.fmt.allocPrint(a, "speech/{s}.unpack", .{folder});
        s.root.dir.deleteTree(s.io, tmp) catch {};
        s.root.dir.createDirPath(s.io, tmp) catch return error.Disk;
        defer s.root.dir.deleteTree(s.io, tmp) catch {};
        const archive = try std.fs.path.join(a, &.{ s.root.path, rel, f.name });
        const into = try std.fs.path.join(a, &.{ s.root.path, tmp });
        const run = std.process.run(a, s.io, .{ .argv = &.{ "/usr/bin/tar", "-xjf", archive, "-C", into, "--strip-components", "1" } }) catch return error.Disk;
        if (run.term != .exited or run.term.exited != 0) return error.Corrupt;
        for (f.take) |member| {
            const from = try std.fs.path.join(a, &.{ tmp, member });
            const to = try std.fs.path.join(a, &.{ rel, std.fs.path.basename(member) });
            s.root.dir.rename(from, s.root.dir, to, s.io) catch return error.Corrupt;
        }
        dir.deleteFile(s.io, f.name) catch {};
    }

    /// Deletes a model's files; the engine goes with the last one.
    pub fn remove(s: *Speech, m: *const catalog.Model) void {
        if (s.getting == m and s.download_thread != null) return;
        if (s.child_model == m and !s.busy()) s.endWorker();
        var buf: [64]u8 = undefined;
        s.root.dir.deleteTree(s.io, std.fmt.bufPrint(&buf, "speech/{s}", .{m.id}) catch return) catch {};
        s.have = @splat(null);
        for (&catalog.models) |*other| {
            if (s.present("speech/{s}", .{other.id})) return;
        }
        s.root.dir.deleteTree(s.io, "speech/engine") catch {};
    }

    pub fn startRecording(s: *Speech) record.Error!void {
        if (s.recorder != null or s.busy()) return;
        s.root.dir.createDirPath(s.io, "speech") catch return error.NoMicrophone;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/speech/recording.wav", .{s.root.path}, 0) catch return error.NoMicrophone;
        s.recorder = try record.Recorder.start(path);
        s.recording_since_ms = util.nowMs(s.io);
    }


    /// Ends the recording and has `source` turn it into text. For the
    /// system's recogniser this is the main thread's own work.
    pub fn stopRecording(s: *Speech, source: Source) !void {
        const r = s.recorder orelse return;
        s.recorder = null;
        r.stop();
        _ = s.result_arena.reset(.retain_capacity);
        s.result = .{};
        s.transcribe_done.store(false, .release);
        const al = s.result_arena.allocator();
        const kept: Source = switch (source) {
            .system => {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const path = try std.fmt.bufPrintSentinel(&buf, "{s}/speech/recording.wav", .{s.root.path}, 0);
                s.left_computer = !try system.start(path, s.wake, s.wake_ctx);
                s.listening = true;
                s.listening_since = util.nowSec(s.io);
                return;
            },
            // The settings may change while the thread works.
            .online => |o| .{ .online = .{ .url = try al.dupe(u8, o.url), .model = try al.dupe(u8, o.model) } },
            .local => |m| .{ .local = m },
        };
        s.transcribe_thread = try std.Thread.spawn(.{}, transcribeMain, .{ s, kept });
    }

    fn transcribeMain(s: *Speech, source: Source) void {
        s.result = switch (source) {
            .system => unreachable,
            .local => |m| s.ask(m) catch |e| .{ .@"error" = @errorName(e) },
            .online => |o| s.send(o.url, o.model) catch |e| .{ .@"error" = @errorName(e) },
        };
        // The audio is not kept.
        s.root.delete("speech/recording.wav");
        s.transcribe_done.store(true, .release);
        s.wake(s.wake_ctx);
    }

    fn send(s: *Speech, url: []const u8, model: []const u8) !worker.Reply {
        const a = s.result_arena.allocator();
        const wav = try s.root.read(s.gpa, "speech/recording.wav", 8 << 20) orelse return error.NoRecording;
        defer s.gpa.free(wav);
        var buf: [300]u8 = undefined;
        const account = online.account(&buf, url) orelse return .{ .@"error" = "The service's address is not valid." };
        var key: ?[]u8 = null;
        defer if (key) |k| secrets.wipe(s.gpa, k);
        key = secrets.get(s.gpa, account) catch |e| return .{ .@"error" = secrets.explain(e) };
        return online.transcribe(s.gpa, a, url, model, key, wav, &s.quitting);
    }

    fn ask(s: *Speech, m: *const catalog.Model) !worker.Reply {
        const a = s.result_arena.allocator();
        if (s.child_model != m) s.endWorker();
        const wav = try std.fs.path.join(a, &.{ s.root.path, "speech/recording.wav" });
        // A worker that ended for being idle is replaced, once.
        var attempt: u8 = 0;
        while (true) : (attempt += 1) {
            if (s.quitting.load(.acquire)) return error.Quitting;
            if (s.child == null) {
                var exe: [std.fs.max_path_bytes]u8 = undefined;
                const self = exe[0..try std.process.executablePath(s.io, &exe)];
                s.child = try stdio.Child.spawn(s.gpa, s.io, &.{
                    self,                                                   worker.flag,
                    try std.fs.path.join(a, &.{ s.root.path, "speech/engine" }),
                    try std.fs.path.join(a, &.{ s.root.path, "speech", m.id }),
                    @tagName(m.kind),                                       idle_seconds,
                }, s.environ, &[_]struct { name: []const u8, value: []const u8 }{});
                s.child_model = m;
            }
            const line = s.exchange(a, wav) catch |e| {
                s.endWorker();
                if (attempt == 0) continue;
                return e;
            };
            return util.fromJson(worker.Reply, a, line);
        }
    }

    fn exchange(s: *Speech, a: std.mem.Allocator, wav: []const u8) ![]const u8 {
        const ch = s.child.?;
        const guard = try ch.watch(120);
        defer guard.done();
        try ch.send(wav);
        while (true) {
            const line = try ch.receive(a);
            // Anything else is the engine's own printing.
            if (std.mem.findScalar(u8, line, 0x1e)) |at| return line[at + 1 ..];
        }
    }

    pub const Outcome = union(enum) { none, text: []const u8, problem: []const u8 };

    /// Called on the main thread each frame: ends finished work.
    pub fn poll(s: *Speech) Outcome {
        if (s.download_thread != null and s.download_done.load(.acquire)) {
            s.download_thread.?.join();
            s.download_thread = null;
            s.have = @splat(null);
            if (s.download_error == null) s.getting = null;
        }
        if (s.transcribe_thread != null and s.transcribe_done.load(.acquire)) {
            s.transcribe_thread.?.join();
            s.transcribe_thread = null;
            if (s.result.@"error".len > 0) return .{ .problem = s.result.@"error" };
            return .{ .text = s.result.text };
        }
        if (s.listening) if (system.take()) |answer| {
            s.listening = false;
            s.root.delete("speech/recording.wav");
            if (answer.failure.len > 0) return .{ .problem = answer.failure };
            return .{ .text = answer.text };
        } else if (util.nowSec(s.io) - s.listening_since > listen_timeout_s) {
            system.cancel();
            s.listening = false;
            s.root.delete("speech/recording.wav");
            return .{ .problem = "macOS gave no answer." };
        };
        return .none;
    }
};
