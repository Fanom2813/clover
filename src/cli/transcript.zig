//! Messages an installed agent has not seen, as one prompt: the whole
//! conversation for a new session, or what happened since it last answered.
const std = @import("std");
const history = @import("../core/history.zig");
const util = @import("../core/util.zig");

/// Earlier tool results are shortened to this.
const result_max = 2000;

/// `pictures` is set if some were left out (they are not passed on).
pub fn build(a: std.mem.Allocator, messages: []const history.Message, resumed: bool, pictures: *bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var spoken: usize = 0;
    for (messages) |m| spoken += @intFromBool(!m.failed);
    if (spoken > 1) try out.appendSlice(a, if (resumed) "Since your last reply, this was said (some perhaps by another model). Reply to my last message.\n" else "This is our conversation so far. Reply to my last message.\n");
    for (messages) |m| {
        if (m.failed) continue;
        if (m.role == .assistant and m.content.len == 0) continue;
        if (spoken > 1) try out.appendSlice(a, switch (m.role) {
            .user => "\n\n## Me\n",
            .assistant => "\n\n## You\n",
            .tool => "\n\n## A tool's result\n",
        });
        try out.appendSlice(a, if (m.role == .tool) util.clip(m.content, result_max) else m.content);
        for (m.files) |f| {
            if (f.mime.len > 0) pictures.* = true else try out.print(a, "\n\nFile: {s}\n```\n{s}\n```", .{ f.name, f.data });
        }
    }
    return out.items;
}

test "one message is sent as it is, more as a conversation" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var pictures = false;
    try std.testing.expectEqualStrings("hi", try build(a, &.{.{ .role = .user, .content = "hi" }}, false, &pictures));
    const long = try build(a, &.{ .{ .role = .user, .content = "one" }, .{ .role = .assistant, .content = "two" }, .{ .role = .user, .content = "three" } }, false, &pictures);
    try std.testing.expect(std.mem.indexOf(u8, long, "## You\ntwo") != null);
    try std.testing.expect(std.mem.endsWith(u8, long, "## Me\nthree"));
    try std.testing.expect(!pictures);
}
