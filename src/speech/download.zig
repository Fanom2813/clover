//! A download that can be stopped, and picked up where it was: bytes go to
//! `<name>.part`, the next try asks only for the rest, and the file takes its
//! name once its size and SHA-256 are right.
const std = @import("std");
const net = @import("../core/net.zig");
const Io = std.Io;

pub const Error = error{ Cancelled, Network, BadAnswer, Corrupt, Disk, OutOfMemory };

pub const Progress = struct {
    /// Bytes of the current set on disk; read by the UI.
    done: std.atomic.Value(u64) = .init(0),
    cancel: std.atomic.Value(bool) = .init(false),
};

const Sink = struct {
    io: Io,
    file: Io.File,
    offset: u64,
    limit: u64,
    base: u64,
    progress: *Progress,
    location: [2048]u8 = undefined,
    location_len: usize = 0,
    started: bool = false,
    status: u16 = 0,
    failed: ?Error = null,

    fn header(p: *anyopaque, name: []const u8, value: []const u8) void {
        const s: *Sink = @ptrCast(@alignCast(p));
        if (!std.ascii.eqlIgnoreCase(name, "location")) return;
        const v = std.mem.trim(u8, value, " \r\n");
        if (v.len > s.location.len) return;
        @memcpy(s.location[0..v.len], v);
        s.location_len = v.len;
    }

    fn data(p: *anyopaque, status: u16, bytes: []const u8) bool {
        const s: *Sink = @ptrCast(@alignCast(p));
        s.status = status;
        if (status >= 300) return true;
        if (!s.started) {
            s.started = true;
            // The whole file again: the server ignored the range asked for.
            if (status != 206) {
                s.offset = 0;
                s.file.setLength(s.io, 0) catch return s.fail(error.Disk);
            }
        }
        if (s.offset + bytes.len > s.limit) return s.fail(error.BadAnswer);
        s.file.writePositionalAll(s.io, bytes, s.offset) catch return s.fail(error.Disk);
        s.offset += bytes.len;
        s.progress.done.store(s.base + s.offset, .release);
        return true;
    }

    fn fail(s: *Sink, e: Error) bool {
        s.failed = e;
        return false;
    }
};

/// Fetches `url` into `dir/name`. `base` is what was already counted before
/// this file in a set.
pub fn fetch(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, url: []const u8, name: []const u8, size: u64, sha256: []const u8, base: u64, progress: *Progress) Error!void {
    if (dir.statFile(io, name, .{})) |s| {
        if (s.size == size) {
            progress.done.store(base + size, .release);
            return;
        }
    } else |_| {}
    var part_buf: [256]u8 = undefined;
    const part = std.fmt.bufPrint(&part_buf, "{s}.part", .{name}) catch return error.Disk;
    {
        const file = dir.createFile(io, part, .{ .truncate = false, .read = true }) catch return error.Disk;
        defer file.close(io);
        var have = file.length(io) catch return error.Disk;
        if (have > size) {
            file.setLength(io, 0) catch return error.Disk;
            have = 0;
        }
        progress.done.store(base + have, .release);
        var current_buf: [2048]u8 = undefined;
        var current: []const u8 = url;
        var hops: u8 = 0;
        while (have < size) {
            var range_buf: [48]u8 = undefined;
            const range = std.fmt.bufPrint(&range_buf, "bytes={d}-", .{have}) catch unreachable;
            var sink: Sink = .{ .io = io, .file = file, .offset = have, .limit = size, .base = base, .progress = progress };
            // No credentials go with it, so a redirect gives nothing away.
            const result = net.stream(gpa, .{ .url = current, .headers = if (have > 0) &.{.{ .name = "Range", .value = range }} else &.{}, .idle_timeout = 60, .cancel = &progress.cancel }, .{ .ctx = &sink, .header = Sink.header, .data = Sink.data });
            if (sink.failed) |e| return e;
            const status = result catch |e| return switch (e) {
                error.Cancelled => error.Cancelled,
                error.OutOfMemory => error.OutOfMemory,
                else => error.Network,
            };
            if (status >= 300 and status < 400) {
                hops += 1;
                if (hops > 5 or sink.location_len == 0) return error.BadAnswer;
                const next = sink.location[0..sink.location_len];
                if (std.mem.startsWith(u8, next, "/")) {
                    // Relative to the host that sent it.
                    const scheme = (std.mem.indexOf(u8, current, "://") orelse return error.BadAnswer) + 3;
                    const host_end = std.mem.indexOfScalarPos(u8, current, scheme, '/') orelse current.len;
                    var tmp: [2048]u8 = undefined;
                    const joined = std.fmt.bufPrint(&tmp, "{s}{s}", .{ current[0..host_end], next }) catch return error.BadAnswer;
                    @memcpy(current_buf[0..joined.len], joined);
                    current = current_buf[0..joined.len];
                } else {
                    @memcpy(current_buf[0..next.len], next);
                    current = current_buf[0..next.len];
                }
                continue;
            }
            if (status != 200 and status != 206) return error.BadAnswer;
            // Cut off early: what arrived stays for the next try.
            if (sink.offset < size) return error.Network;
            have = sink.offset;
        }
    }
    if (!try matches(io, dir, part, sha256)) {
        dir.deleteFile(io, part) catch {};
        return error.Corrupt;
    }
    dir.rename(part, dir, name, io) catch return error.Disk;
}

fn matches(io: Io, dir: Io.Dir, name: []const u8, sha256: []const u8) Error!bool {
    const file = dir.openFile(io, name, .{}) catch return error.Disk;
    defer file.close(io);
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var at: u64 = 0;
    while (true) {
        const n = file.readPositionalAll(io, &buf, at) catch return error.Disk;
        if (n == 0) break;
        hash.update(buf[0..n]);
        at += n;
    }
    const got = std.fmt.bytesToHex(hash.finalResult(), .lower);
    return std.mem.eql(u8, &got, sha256);
}

pub fn explain(e: Error) []const u8 {
    return switch (e) {
        error.Cancelled => "Paused.",
        error.Network => "The connection dropped. Resume continues from where it stopped.",
        error.BadAnswer => "The server did not send the file.",
        error.Corrupt => "The file did not match its checksum and was removed. Try again.",
        error.Disk => "Could not write to disk.",
        error.OutOfMemory => "Out of memory.",
    };
}
