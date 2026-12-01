//! Skills: folders holding a `SKILL.md` (name and description in front
//! matter, instructions after), read from Clover's `skills` folder and,
//! if the user asks, Claude Code's.
const std = @import("std");
const util = @import("../core/util.zig");
const Io = std.Io;

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    /// The skill's folder, absolute.
    dir: []const u8,
};

pub const max_skill = 128 * 1024;

pub const FrontMatter = struct { name: []const u8 = "", description: []const u8 = "", body: []const u8 };

/// Reads `---` front matter: plain `key: value`, quoted values, and the
/// `>`/`|` or indented continuation forms.
pub fn parse(arena: std.mem.Allocator, text: []const u8) !FrontMatter {
    var out: FrontMatter = .{ .body = text };
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = std.mem.trimEnd(u8, lines.next() orelse return out, "\r ");
    if (!std.mem.eql(u8, first, "---")) return out;
    var key: []const u8 = "";
    var value: std.ArrayList(u8) = .empty;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r ");
        const end = std.mem.eql(u8, line, "---");
        const continued = !end and line.len > 0 and (line[0] == ' ' or line[0] == '\t');
        if (!continued) {
            const v = std.mem.trim(u8, value.items, " \"'");
            if (std.mem.eql(u8, key, "name")) out.name = try arena.dupe(u8, v);
            if (std.mem.eql(u8, key, "description")) out.description = try arena.dupe(u8, v);
            key = "";
            value.clearRetainingCapacity();
        }
        if (end) {
            out.body = std.mem.trimStart(u8, lines.rest(), "\r\n");
            return out;
        }
        if (continued) {
            if (value.items.len > 0) try value.append(arena, ' ');
            try value.appendSlice(arena, std.mem.trim(u8, line, " \t"));
        } else if (std.mem.indexOfScalar(u8, line, ':')) |c| {
            key = line[0..c];
            const v = std.mem.trim(u8, line[c + 1 ..], " ");
            if (!std.mem.startsWith(u8, v, ">") and !std.mem.startsWith(u8, v, "|")) try value.appendSlice(arena, v);
        }
    }
    return .{ .body = text };
}

/// Adds the skills under `root` (absolute) to `list`; a name already there wins.
pub fn scan(arena: std.mem.Allocator, io: Io, root: []const u8, list: *std.ArrayList(Skill)) !void {
    var dir = Io.Dir.openDirAbsolute(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    var buf: [512]u8 = undefined;
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory and entry.kind != .sym_link) continue;
        if (!util.isSafeName(entry.name)) continue;
        const rel = try std.fmt.bufPrint(&buf, "{s}/SKILL.md", .{entry.name});
        const text = dir.readFileAlloc(io, rel, arena, .limited(max_skill)) catch continue;
        const fm = try parse(arena, text);
        const name = if (util.isSafeName(fm.name)) fm.name else try arena.dupe(u8, entry.name);
        for (list.items) |s| {
            if (std.mem.eql(u8, s.name, name)) break;
        } else try list.append(arena, .{
            .name = name,
            .description = try arena.dupe(u8, util.clip(fm.description, 600)),
            .dir = try std.fs.path.join(arena, &.{ root, entry.name }),
        });
        if (list.items.len >= 500) break;
    }
}

/// A path inside a skill's folder, with no way out of it.
pub fn safeRelative(path: []const u8) bool {
    if (path.len == 0 or path.len > 256 or std.fs.path.isAbsolute(path)) return false;
    if (std.mem.indexOfAny(u8, path, "\\:\x00") != null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return false;
    return true;
}

/// A skill's instructions (`file` empty) or one of its files.
pub fn read(arena: std.mem.Allocator, io: Io, skill: Skill, file: []const u8) ![]const u8 {
    const name = if (file.len == 0) "SKILL.md" else file;
    if (!safeRelative(name)) return error.BadPath;
    var dir = try Io.Dir.openDirAbsolute(io, skill.dir, .{});
    defer dir.close(io);
    if (!try inside(io, dir, name)) return error.BadPath;
    const text = try dir.readFileAlloc(io, name, arena, .limited(max_skill));
    return if (file.len == 0) (try parse(arena, text)).body else text;
}

/// Whether `name` still lies in the skill's folder once links are followed:
/// a link in a downloaded skill must not reach the user's other files.
fn inside(io: Io, dir: Io.Dir, name: []const u8) !bool {
    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = base_buf[0..try dir.realPath(io, &base_buf)];
    const file = file_buf[0..try dir.realPathFile(io, name, &file_buf)];
    return file.len > base.len + 1 and std.mem.startsWith(u8, file, base) and std.fs.path.isSep(file[base.len]);
}

/// Runs a script from the skill's folder and returns its output. The caller
/// has asked the user first.
pub fn run(arena: std.mem.Allocator, io: Io, skill: Skill, script: []const u8, args: []const []const u8) !struct { text: []const u8, failed: bool } {
    if (!safeRelative(script)) return error.BadPath;
    {
        var dir = try Io.Dir.openDirAbsolute(io, skill.dir, .{});
        defer dir.close(io);
        if (!try inside(io, dir, script)) return error.BadPath;
    }
    const full = try std.fs.path.join(arena, &.{ skill.dir, script });
    var argv: std.ArrayList([]const u8) = .empty;
    const ext = std.fs.path.extension(script);
    if (std.mem.eql(u8, ext, ".py")) try argv.append(arena, if (@import("builtin").os.tag == .windows) "python" else "python3") else if (std.mem.eql(u8, ext, ".sh")) try argv.append(arena, "sh") else if (std.mem.eql(u8, ext, ".js")) try argv.append(arena, "node");
    try argv.append(arena, full);
    try argv.appendSlice(arena, args);
    const r = try std.process.run(arena, io, .{
        .argv = argv.items,
        .cwd = .{ .path = skill.dir },
        .stdout_limit = .limited(32 * 1024),
        .stderr_limit = .limited(8 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
        .create_no_window = true,
    });
    const ok = r.term == .exited and r.term.exited == 0;
    return .{ .text = try std.mem.concat(arena, u8, &.{ r.stdout, r.stderr }), .failed = !ok };
}

test "front matter forms" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try parse(a, "---\nname: pdf\ndescription: >\n  Reads\n  files\nother: x\n---\n\n# Body\n");
    try std.testing.expectEqualStrings("pdf", f.name);
    try std.testing.expectEqualStrings("Reads files", f.description);
    try std.testing.expectEqualStrings("# Body\n", f.body);
    const g = try parse(a, "no front matter");
    try std.testing.expectEqualStrings("no front matter", g.body);
    try std.testing.expect(safeRelative("scripts/a.py"));
    try std.testing.expect(!safeRelative("../x") and !safeRelative("/etc/passwd") and !safeRelative("a/../b"));
}

test "a link out of a skill's folder is refused" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "skill");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret", .data = "private" });
    try tmp.dir.writeFile(io, .{ .sub_path = "skill/ok.txt", .data = "fine" });
    try tmp.dir.symLink(io, "../secret", "skill/link", .{});
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    const skill: Skill = .{ .name = "s", .description = "", .dir = try std.fs.path.join(a, &.{ base, "skill" }) };
    try std.testing.expectEqualStrings("fine", try read(a, io, skill, "ok.txt"));
    try std.testing.expectError(error.BadPath, read(a, io, skill, "link"));
}
