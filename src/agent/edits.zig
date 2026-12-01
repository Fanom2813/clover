//! Reading and changing files for the model. A path is resolved through its
//! links first, so what is approved is what is touched.
const std = @import("std");
const Io = std.Io;
const shells = @import("shells.zig");

const read_max = 4 << 20;
const shown_max = 48 * 1024;
const shown_lines = 2000;

pub const Resolved = struct {
    /// The real, absolute path.
    path: []const u8,
    /// In the project folder.
    inside: bool,
    /// A file that can change what runs later: asked about even when edits
    /// are accepted.
    protected: bool,
};

fn realOf(a: std.mem.Allocator, io: Io, path: []const u8) !?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = Io.Dir.cwd().realPathFile(io, path, &buf) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    return try a.dupe(u8, buf[0..n]);
}

pub fn resolve(a: std.mem.Allocator, io: Io, folder: []const u8, path: []const u8) !Resolved {
    if (path.len == 0) return error.BadPath;
    const root = try realOf(a, io, folder) orelse return error.NoFolder;
    const full = try std.fs.path.resolve(a, &.{ root, path });
    // The part that exists is resolved; what is yet to be made is appended.
    var existing: []const u8 = full;
    const real = while (true) {
        if (try realOf(a, io, existing)) |r| break r;
        // A link to nowhere would be written through.
        var link: [std.fs.max_path_bytes]u8 = undefined;
        if (Io.Dir.cwd().readLink(io, existing, &link)) |_| return error.BadPath else |_| {}
        existing = std.fs.path.dirname(existing) orelse return error.BadPath;
    };
    const rest = std.mem.trimStart(u8, full[existing.len..], "/\\");
    const target = if (rest.len == 0) real else try std.fs.path.join(a, &.{ real, rest });
    const inside = std.mem.startsWith(u8, target, root) and
        (target.len == root.len or std.fs.path.isSep(target[root.len]) or std.fs.path.isSep(root[root.len - 1]));
    var protected = false;
    var parts = std.mem.tokenizeAny(u8, target, "/\\");
    while (parts.next()) |p| for ([_][]const u8{ ".git", ".claude", ".agents", ".codex", ".ssh", ".aws", ".bashrc", ".zshrc", ".profile", ".mcp.json" }) |name| {
        if (std.ascii.eqlIgnoreCase(p, name)) protected = true;
    };
    return .{ .path = target, .inside = inside, .protected = protected };
}

fn load(a: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(read_max));
    if (std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) return error.NotText;
    return bytes;
}

/// Lines `offset` (from 1) onwards, as many as fit.
pub fn read(a: std.mem.Allocator, io: Io, path: []const u8, offset: usize, limit: usize) ![]const u8 {
    const bytes = try load(a, io, path);
    var start: usize = 0;
    var line: usize = 1;
    while (line < offset and start < bytes.len) : (line += 1)
        start = (std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse bytes.len - 1) + 1;
    var end = start;
    var taken: usize = 0;
    const most = if (limit == 0) shown_lines else @min(limit, shown_lines);
    while (end < bytes.len and taken < most) : (taken += 1) {
        const next = if (std.mem.indexOfScalarPos(u8, bytes, end, '\n')) |n| n + 1 else bytes.len;
        if (next - start > shown_max) break;
        end = next;
    }
    // One line longer than all that fits: its beginning.
    if (end == start and start < bytes.len) {
        var out: std.ArrayList(u8) = .empty;
        try shells.appendClean(a, &out, bytes[start..@min(bytes.len, start + shown_max)]);
        try out.appendSlice(a, "\n[line cut short]");
        return out.items;
    }
    if (start == 0 and end == bytes.len) return bytes;
    if (start >= bytes.len) return "[nothing at or after that line]";
    return std.fmt.allocPrint(a, "{s}[lines {d}-{d}; more in the file]", .{ bytes[start..end], line, line + taken - 1 });
}

pub fn write(io: Io, path: []const u8, content: []const u8) !void {
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |d| try cwd.createDirPath(io, d);
    try cwd.writeFile(io, .{ .sub_path = path, .data = content });
}

/// Replaces `old` with `new`, which must name one place unless `all`.
/// Returns how many were replaced.
pub fn edit(a: std.mem.Allocator, io: Io, path: []const u8, old: []const u8, new: []const u8, all: bool) !usize {
    if (old.len == 0 or std.mem.eql(u8, old, new)) return error.NothingToChange;
    const bytes = try load(a, io, path);
    const found = std.mem.count(u8, bytes, old);
    if (found == 0) return error.TextNotFound;
    if (found > 1 and !all) return error.TextNotUnique;
    try write(io, path, try std.mem.replaceOwned(u8, a, bytes, old, new));
    return found;
}

test "paths resolve through links, and edits must name one place" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "project/.git");
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.symLink(io, "../elsewhere", "project/out", .{});
    try tmp.dir.symLink(io, "../elsewhere/none", "project/dangling", .{});
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    const folder = try std.fs.path.join(a, &.{ base, "project" });

    const inner = try resolve(a, io, folder, "new/dir/a.txt");
    try std.testing.expect(inner.inside and !inner.protected);
    try std.testing.expect(!(try resolve(a, io, folder, "out/a.txt")).inside);
    try std.testing.expect(!(try resolve(a, io, folder, "../elsewhere/a.txt")).inside);
    try std.testing.expect(!(try resolve(a, io, folder, "/etc/hosts")).inside);
    try std.testing.expect(!(try resolve(a, io, folder, "../project-other")).inside);
    try std.testing.expect((try resolve(a, io, folder, ".git/config")).protected);
    try std.testing.expectError(error.BadPath, resolve(a, io, folder, "dangling"));

    try write(io, inner.path, "one\ntwo\ntwo\n");
    try std.testing.expectError(error.TextNotUnique, edit(a, io, inner.path, "two", "2", false));
    try std.testing.expectError(error.TextNotFound, edit(a, io, inner.path, "three", "3", false));
    try std.testing.expectEqual(2, try edit(a, io, inner.path, "two", "2", true));
    try std.testing.expectEqualStrings("one\n2\n2\n", try read(a, io, inner.path, 1, 0));
    try std.testing.expectEqualStrings("2\n[lines 2-2; more in the file]", try read(a, io, inner.path, 2, 1));
}
