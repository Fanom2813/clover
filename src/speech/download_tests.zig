//! The resumable download, against the loopback server.
const std = @import("std");
const download = @import("download.zig");
const mock = @import("../testing/mock_server.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;
const body = "abcdefghijklmnopqrstuvwxyz";
const sha = "71c480df93d6ae2f1efad1447c66c9525e316218cf51fc8d9ed832f2daf18b73";

var asked_from = std.atomic.Value(u32).init(0);

fn rangeStart(head: []const u8) ?u32 {
    const at = std.mem.indexOf(u8, head, "Range: bytes=") orelse return null;
    const rest = head[at + "Range: bytes=".len ..];
    return std.fmt.parseInt(u32, rest[0 .. std.mem.indexOfScalar(u8, rest, '-') orelse return null], 10) catch null;
}

fn handle(path: []const u8, head: []const u8, _: []const u8) mock.Reply {
    const from = rangeStart(head);
    asked_from.store(from orelse 0, .release);
    if (std.mem.eql(u8, path, "/moved")) return .{ .status = 302, .headers = "Location: /ranged\r\n", .body = "" };
    // Hands over only the first ten bytes, as a dropped connection would.
    if (std.mem.eql(u8, path, "/short") and from == null) return .{ .body = body[0..10] };
    if (std.mem.eql(u8, path, "/ranged") or std.mem.eql(u8, path, "/short")) {
        if (from) |f| return .{ .status = 206, .body = body[f..] };
        return .{ .body = body };
    }
    if (std.mem.eql(u8, path, "/ignores-range")) return .{ .body = body };
    return .{ .status = 404, .body = "" };
}

fn run(server: *mock.Server, dir: std.Io.Dir, path: []const u8, name: []const u8, expected: []const u8) download.Error!void {
    var buf: [128]u8 = undefined;
    const url = std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}{s}", .{ server.port, path }) catch unreachable;
    var progress: download.Progress = .{};
    return download.fetch(gpa, io, dir, url, name, body.len, expected, 0, &progress);
}

fn expectFile(dir: std.Io.Dir, name: []const u8) !void {
    const got = try dir.readFileAlloc(io, name, gpa, .limited(100));
    defer gpa.free(got);
    try std.testing.expectEqualStrings(body, got);
}

test "a download resumes, follows a redirect, restarts and checks" {
    const server = try mock.Server.start(gpa, io, handle);
    defer server.stop(gpa);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = tmp.dir;

    // Cut off after ten bytes: they stay, and the next try asks for the rest.
    try std.testing.expectError(error.Network, run(server, dir, "/short", "a", sha));
    try std.testing.expectEqual(10, (try dir.statFile(io, "a.part", .{})).size);
    try run(server, dir, "/short", "a", sha);
    try std.testing.expectEqual(10, asked_from.load(.acquire));
    try expectFile(dir, "a");

    // A redirect keeps the range.
    {
        const part = try dir.createFile(io, "b.part", .{});
        defer part.close(io);
        try part.writeStreamingAll(io, body[0..5]);
    }
    try run(server, dir, "/moved", "b", sha);
    try std.testing.expectEqual(5, asked_from.load(.acquire));
    try expectFile(dir, "b");

    // A server that sends everything again: the part is started over.
    {
        const part = try dir.createFile(io, "c.part", .{});
        defer part.close(io);
        try part.writeStreamingAll(io, "XXXXX");
    }
    try run(server, dir, "/ignores-range", "c", sha);
    try expectFile(dir, "c");

    // The wrong bytes are not kept.
    try std.testing.expectError(error.Corrupt, run(server, dir, "/ranged", "d", &@as([64]u8, @splat('0'))));
    try std.testing.expectError(error.FileNotFound, dir.statFile(io, "d.part", .{}));
    try std.testing.expectError(error.BadAnswer, run(server, dir, "/gone", "e", sha));
}

// `CLOVER_LIVE_SPEECH=1 zig build test -Dshots=true`: the real hosts, whose
// redirects the loopback server cannot stand in for. Downloads and checks
// only; nothing downloaded is run.
test "live: the engine and a model file download from their hosts" {
    if (std.c.getenv("CLOVER_LIVE_SPEECH") == null) return error.SkipZigTest;
    const catalog = @import("catalog.zig");
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const multi = catalog.find("multi").?;
    var wanted = [_]catalog.File{ catalog.engine orelse return, multi.files[0], multi.files[2] };
    for (&wanted) |f| {
        var progress: download.Progress = .{};
        try download.fetch(gpa, io, tmp.dir, f.url, f.name, f.size, f.sha256, 0, &progress);
        try std.testing.expectEqual(f.size, progress.done.load(.acquire));
        std.debug.print("\nfetched {s}: {d} bytes, checksum ok", .{ f.name, f.size });
    }
}

fn transcribed(path: []const u8, head: []const u8, sent: []const u8) mock.Reply {
    const ok = std.mem.eql(u8, path, "/v1/audio/transcriptions") and std.mem.indexOf(u8, head, "multipart/form-data; boundary=") != null and
        std.mem.indexOf(u8, sent, "name=\"model\"\r\n\r\nm1\r\n") != null and std.mem.indexOf(u8, sent, "RIFFxxxx") != null;
    if (std.mem.indexOf(u8, head, "Authorization: Bearer good") == null) return .{ .status = 401, .body = "{}" };
    return if (ok) .{ .body = "{\"text\":\" hello there \"}" } else .{ .status = 400, .body = "{}" };
}

test "an online service gets the recording and its key" {
    const online = @import("online.zig");
    const server = try mock.Server.start(gpa, io, transcribed);
    defer server.stop(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/v1/", .{server.port});
    var cancel: std.atomic.Value(bool) = .init(false);
    const said = try online.transcribe(gpa, arena.allocator(), url, "m1", "good", "RIFFxxxx", &cancel);
    try std.testing.expectEqualStrings("hello there", said.text);
    const refused = try online.transcribe(gpa, arena.allocator(), url, "m1", "bad", "RIFFxxxx", &cancel);
    try std.testing.expectEqualStrings("The service refused the API key.", refused.@"error");
    const insecure = try online.transcribe(gpa, arena.allocator(), "http://example.com/v1", "m1", "good", "RIFF", &cancel);
    try std.testing.expect(std.mem.indexOf(u8, insecure.@"error", "https") != null);
}
