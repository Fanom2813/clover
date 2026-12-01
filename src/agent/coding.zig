//! The tools that work in the project folder: their schemas, what each mode
//! lets through without asking, and running them.
const std = @import("std");
const util = @import("../core/util.zig");
const openai = @import("../providers/openai.zig");
const config = @import("../core/config.zig");
const shells = @import("shells.zig");
const edits = @import("edits.zig");

pub const Kind = enum { bash, bash_output, bash_stop, read_file, write_file, edit_file };

pub const default_timeout_s = 120;
pub const max_timeout_s = 600;

pub const definitions = [_]struct { kind: Kind, tool: openai.Tool }{
    .{ .kind = .bash, .tool = .{ .name = "bash", .description = "Run a shell command in the project folder. Each call is a new shell. A command still running at its timeout moves to the background. Set background for servers and watchers.", .schema = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"},\"background\":{\"type\":\"boolean\"},\"timeout\":{\"type\":\"integer\",\"description\":\"Seconds, default 120, at most 600\"}},\"required\":[\"command\"]}" } },
    .{ .kind = .bash_output, .tool = .{ .name = "bash_output", .description = "The state and latest output of a background command.", .schema = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"integer\"},\"wait\":{\"type\":\"integer\",\"description\":\"Seconds to wait for it to end first, at most 600\"}},\"required\":[\"id\"]}" } },
    .{ .kind = .bash_stop, .tool = .{ .name = "bash_stop", .description = "Stop a background command.", .schema = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"integer\"}},\"required\":[\"id\"]}" } },
    .{ .kind = .read_file, .tool = .{ .name = "read_file", .description = "Read a text file. Use offset and limit (lines) for long ones.", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"offset\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"path\"]}" } },
    .{ .kind = .write_file, .tool = .{ .name = "write_file", .description = "Create a file, or replace all of its content.", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}" } },
    .{ .kind = .edit_file, .tool = .{ .name = "edit_file", .description = "Replace exact text in a file. `old` must occur exactly once unless replace_all.", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"old\":{\"type\":\"string\"},\"new\":{\"type\":\"string\"},\"replace_all\":{\"type\":\"boolean\"}},\"required\":[\"path\",\"old\",\"new\"]}" } },
};

pub const Args = struct {
    command: []const u8 = "",
    background: bool = false,
    timeout: u32 = 0,
    id: u32 = 0,
    wait: u32 = 0,
    path: []const u8 = "",
    offset: usize = 1,
    limit: usize = 0,
    content: ?[]const u8 = null,
    old: []const u8 = "",
    new: ?[]const u8 = null,
    replace_all: bool = false,
};

/// What the user is asked before a call may run.
pub const Ask = struct {
    title: []const u8,
    detail: []const u8,
    /// "For this session" covers calls with the same key.
    key: []const u8,
};

/// Null when the mode lets the call run without asking.
pub fn ask(a: std.mem.Allocator, mode: config.Mode, kind: Kind, args: Args, target: ?edits.Resolved) !?Ask {
    if (mode == .full_access) return null;
    switch (kind) {
        .bash_output, .bash_stop => return null,
        // Every command is asked about: what a shell line does cannot be
        // told reliably from its text. "For this session" means this line.
        .bash => return .{
            .title = if (args.background) "Run a command in the background?" else "Run a command?",
            .detail = args.command,
            .key = try std.mem.concat(a, u8, &.{ "bash\x00", args.command }),
        },
        .read_file => {
            const t = target.?;
            if (t.inside) return null;
            return .{ .title = "Read a file outside the project folder?", .detail = t.path, .key = try std.mem.concat(a, u8, &.{ "read\x00", t.path }) };
        },
        .write_file, .edit_file => {
            const t = target.?;
            const ordinary = t.inside and !t.protected;
            if (ordinary and mode == .accept_edits) return null;
            const change = if (kind == .write_file)
                try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ t.path, util.clip(args.content orelse "", 3000) })
            else
                try std.fmt.allocPrint(a, "{s}\n\n--- remove\n{s}\n+++ add\n{s}", .{ t.path, util.clip(args.old, 1500), util.clip(args.new orelse "", 1500) });
            return .{
                .title = if (!t.inside) "Change a file outside the project folder?" else if (t.protected) "Change a protected file?" else "Change a file?",
                .detail = change,
                // One answer covers the folder's ordinary files, no others.
                .key = if (ordinary) "edit" else try std.mem.concat(a, u8, &.{ "edit\x00", t.path }),
            };
        },
    }
}

pub fn explain(e: anyerror) []const u8 {
    return switch (e) {
        error.FileNotFound => "there is no such file",
        error.NotText => "the file is not UTF-8 text",
        error.StreamTooLong => "the file is larger than 4 MB; use a command to read part of it",
        error.TextNotFound => "`old` was not found in the file",
        error.TextNotUnique => "`old` occurs more than once; include more of the surrounding text, or set replace_all",
        error.NothingToChange => "`old` is empty or the same as `new`",
        error.BadPath => "the path is not usable",
        error.NoFolder => "the project folder no longer exists",
        error.TooManyCommands => "8 commands are already running; stop one first",
        error.AccessDenied, error.PermissionDenied => "permission was denied",
        error.IsDir => "that is a folder",
        else => @errorName(e),
    };
}

/// A command's state as the model is told it.
pub fn report(a: std.mem.Allocator, i: shells.Info) ![]const u8 {
    const status = switch (i.state) {
        .running => try std.fmt.allocPrint(a, "[command {d} is still running]", .{i.id}),
        .killed => "[the command was stopped]",
        .exited => try std.fmt.allocPrint(a, "[exit code {d}]", .{i.code}),
    };
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ i.output, if (i.output.len > 0 and !std.mem.endsWith(u8, i.output, "\n")) "\n" else "", status });
}

test "what each mode asks about" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const in: edits.Resolved = .{ .path = "/p/a", .inside = true, .protected = false };
    const git: edits.Resolved = .{ .path = "/p/.git/config", .inside = true, .protected = true };
    const out: edits.Resolved = .{ .path = "/etc/a", .inside = false, .protected = false };
    const run: Args = .{ .command = "rm -rf x" };

    try std.testing.expect(try ask(a, .supervised, .bash, run, null) != null);
    try std.testing.expect(try ask(a, .accept_edits, .bash, run, null) != null);
    try std.testing.expect(try ask(a, .full_access, .bash, run, null) == null);
    try std.testing.expect(try ask(a, .supervised, .edit_file, .{}, in) != null);
    try std.testing.expect(try ask(a, .accept_edits, .edit_file, .{}, in) == null);
    try std.testing.expect(try ask(a, .accept_edits, .write_file, .{}, git) != null);
    try std.testing.expect(try ask(a, .accept_edits, .write_file, .{}, out) != null);
    try std.testing.expect(try ask(a, .supervised, .read_file, .{}, in) == null);
    try std.testing.expect(try ask(a, .supervised, .read_file, .{}, out) != null);
    // Allowing ordinary edits does not allow the protected or outside ones.
    try std.testing.expectEqualStrings("edit", (try ask(a, .supervised, .write_file, .{}, in)).?.key);
    try std.testing.expect(!std.mem.eql(u8, "edit", (try ask(a, .supervised, .write_file, .{}, git)).?.key));
}
