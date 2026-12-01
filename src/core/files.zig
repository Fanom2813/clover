//! The few file operations the app needs, relative to its data directory.
//! Files are private to the user; writes replace atomically.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const Root = struct {
    io: Io,
    dir: Io.Dir,
    path: []const u8,

    pub fn open(io: Io, path: []const u8) !Root {
        const dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true } });
        return .{ .io = io, .dir = dir, .path = path };
    }

    pub fn close(r: *Root) void {
        r.dir.close(r.io);
    }

    /// The file's bytes, or null if it is not there.
    pub fn read(r: Root, gpa: std.mem.Allocator, name: []const u8, max: usize) !?[]u8 {
        return r.dir.readFileAlloc(r.io, name, gpa, .limited(max)) catch |e| switch (e) {
            error.FileNotFound => null,
            else => e,
        };
    }

    pub fn write(r: Root, name: []const u8, bytes: []const u8) !void {
        if (std.fs.path.dirname(name)) |d| try r.dir.createDirPath(r.io, d);
        var buf: [256]u8 = undefined;
        var nonce: [8]u8 = undefined;
        r.io.random(&nonce);
        const tmp = try std.fmt.bufPrint(&buf, "{s}.{s}.tmp", .{ name, std.fmt.bytesToHex(nonce, .lower) });
        errdefer r.dir.deleteFile(r.io, tmp) catch {};
        {
            const f = try r.dir.createFile(r.io, tmp, .{ .permissions = private, .exclusive = true });
            defer f.close(r.io);
            try f.writeStreamingAll(r.io, bytes);
            try f.sync(r.io);
        }
        try r.dir.rename(tmp, r.dir, name, r.io);
        try r.syncParent(name);
    }

    fn syncParent(r: Root, name: []const u8) !void {
        if (builtin.os.tag == .macos) {
            // fsync the containing directory so the rename reaches disk too.
            if (std.fs.path.dirname(name)) |parent| {
                var d = try r.dir.openDir(r.io, parent, .{});
                defer d.close(r.io);
                if (std.c.fsync(d.handle) != 0) return error.InputOutput;
            } else if (std.c.fsync(r.dir.handle) != 0) return error.InputOutput;
        }
    }

    /// Appends one line: a conversation grows without being rewritten.
    pub fn appendLine(r: Root, name: []const u8, line: []const u8) !void {
        if (std.fs.path.dirname(name)) |d| try r.dir.createDirPath(r.io, d);
        const f = try r.dir.createFile(r.io, name, .{ .truncate = false, .read = true, .permissions = private, .lock = .exclusive });
        defer f.close(r.io);
        var end = try f.length(r.io);
        // A line cut short by a crash is closed off before the next.
        if (end > 0) {
            var last: [1]u8 = undefined;
            _ = try f.readPositionalAll(r.io, &last, end - 1);
            if (last[0] != '\n') {
                try f.writePositionalAll(r.io, "\n", end);
                end += 1;
            }
        }
        try f.writePositionalAll(r.io, line, end);
        try f.writePositionalAll(r.io, "\n", end + line.len);
        try f.sync(r.io);
        try r.syncParent(name);
    }

    pub fn delete(r: Root, name: []const u8) void {
        r.dir.deleteFile(r.io, name) catch {};
    }

    const private: Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
};
