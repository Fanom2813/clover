//! Clover run again as the process that holds the speech model:
//! `clover --speech-worker <engine dir> <model dir> <kind> <idle seconds>`.
//! One WAV path per line in, one JSON line out. It ends when Clover closes its
//! input (or dies), or after being idle, and the model's memory goes with it.
const std = @import("std");
const builtin = @import("builtin");
const catalog = @import("catalog.zig");
const Engine = @import("engine.zig").Engine;
const util = @import("../core/util.zig");

pub const flag = "--speech-worker";

pub const Reply = struct { text: []const u8 = "", @"error": []const u8 = "" };

pub fn main(gpa: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    if (builtin.os.tag == .windows or args.len < 4) return error.BadArguments;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const kind = std.meta.stringToEnum(catalog.Kind, args[2]) orelse return error.BadArguments;
    const idle = try std.fmt.parseInt(i32, args[3], 10);

    var out = std.Io.File.stdout();
    var engine: ?Engine = null;
    var buf: [4096]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(io, &buf);
    while (true) {
        if (in.interface.bufferedLen() == 0 and !try waitForInput(idle)) return;
        const line = in.interface.takeDelimiterExclusive('\n') catch return;
        if (in.interface.bufferedLen() > 0) in.interface.toss(1);
        if (line.len == 0) continue;
        var turn: std.heap.ArenaAllocator = .init(gpa);
        defer turn.deinit();
        const t = turn.allocator();
        const reply: Reply = reply: {
            // Loaded on the first request, then kept until idle.
            if (engine == null) engine = Engine.load(a, args[0], args[1], kind) catch |e|
                break :reply .{ .@"error" = @errorName(e) };
            const path = try t.dupeSentinel(u8, line, 0);
            break :reply .{ .text = engine.?.transcribe(t, path) catch |e| break :reply .{ .@"error" = @errorName(e) } };
        };
        const json = try util.toJson(t, reply);
        // A first byte no log line starts with, in case the engine prints.
        try out.writeStreamingAll(io, "\x1e");
        try out.writeStreamingAll(io, json);
        try out.writeStreamingAll(io, "\n");
    }
}

/// False once `seconds` pass with nothing to read.
fn waitForInput(seconds: i32) !bool {
    var fds = [_]std.posix.pollfd{.{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 }};
    return try std.posix.poll(&fds, seconds *| 1000) > 0;
}

// The worker is only reached from `main`: this has the tests compile it, and
// through it the engine's calls. Nothing is run or loaded.
test "the worker compiles" {
    _ = &main;
}
