//! An MCP server as a child process: one JSON message per line.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const max_line = 8 << 20;

pub const Child = struct {
    gpa: std.mem.Allocator,
    io: Io,
    process: std.process.Child,
    reader: Io.File.Reader,
    buffer: [16 * 1024]u8 = undefined,

    pub fn spawn(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, environ: *const std.process.Environ.Map, extra: anytype) !*Child {
        var env = try environ.clone(gpa);
        defer env.deinit();
        for (extra) |e| try env.put(e.name, e.value);
        const c = try gpa.create(Child);
        errdefer gpa.destroy(c);
        c.* = .{ .gpa = gpa, .io = io, .process = undefined, .reader = undefined };
        c.process = try std.process.spawn(io, .{
            .argv = argv,
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            // A server's log may name its secrets: not kept.
            .stderr = .ignore,
            .create_no_window = true,
        });
        c.reader = c.process.stdout.?.readerStreaming(io, &c.buffer);
        return c;
    }

    pub fn close(c: *Child) void {
        c.process.kill(c.io);
        c.gpa.destroy(c);
    }

    pub fn send(c: *Child, msg: []const u8) !void {
        const stdin = c.process.stdin orelse return error.Closed;
        try stdin.writeStreamingAll(c.io, msg);
        try stdin.writeStreamingAll(c.io, "\n");
    }

    pub fn receive(c: *Child, arena: std.mem.Allocator) ![]const u8 {
        var out: Io.Writer.Allocating = .init(arena);
        _ = c.reader.interface.streamDelimiterLimit(&out.writer, '\n', .limited(max_line)) catch return error.Closed;
        // The delimiter itself; none means the server went away.
        const nl = c.reader.interface.takeByte() catch return error.Closed;
        std.debug.assert(nl == '\n');
        return out.written();
    }

    pub const Watch = struct {
        child: *Child,
        finished: Io.Event = .unset,
        thread: std.Thread = undefined,

        pub fn done(w: *Watch) void {
            w.finished.set(w.child.io);
            w.thread.join();
            w.child.gpa.destroy(w);
        }

        fn run(w: *Watch, seconds: u32) void {
            const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } };
            w.finished.waitTimeout(w.child.io, timeout) catch |e| switch (e) {
                error.Timeout => w.child.terminate(),
                else => {},
            };
        }
    };

    /// Ends the server if `done` is not called within `seconds`, so a read
    /// from a hung server returns.
    pub fn watch(c: *Child, seconds: u32) !*Watch {
        const w = try c.gpa.create(Watch);
        errdefer c.gpa.destroy(w);
        w.* = .{ .child = c };
        w.thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, Watch.run, .{ w, seconds });
        return w;
    }

    pub fn terminate(c: *Child) void {
        const id = c.process.id orelse return;
        if (builtin.os.tag == .windows) {
            _ = TerminateProcess(id, 1);
        } else {
            std.posix.kill(id, .TERM) catch {};
        }
    }

    extern "kernel32" fn TerminateProcess(h: std.os.windows.HANDLE, code: u32) callconv(.winapi) i32;
};
