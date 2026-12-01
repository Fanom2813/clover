//! A typed command split into arguments: spaces separate, quotes group.
//! No shell is involved, so nothing is expanded or chained.
const std = @import("std");

pub fn split(a: std.mem.Allocator, line: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var started = false;
    for (line) |ch| {
        if (quote != 0) {
            if (ch == quote) quote = 0 else try word.append(a, ch);
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
            started = true;
        } else if (ch == ' ' or ch == '\t' or ch == '\n') {
            if (started) try out.append(a, try word.toOwnedSlice(a));
            started = false;
        } else {
            try word.append(a, ch);
            started = true;
        }
    }
    if (quote != 0) return error.UnclosedQuote;
    if (started) try out.append(a, try word.toOwnedSlice(a));
    return out.items;
}

test "quotes group and nothing is expanded" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const r = try split(arena.allocator(), "  npx -y \"a b\" '' $HOME;rm ");
    try std.testing.expectEqual(5, r.len);
    try std.testing.expectEqualStrings("a b", r[2]);
    try std.testing.expectEqualStrings("", r[3]);
    try std.testing.expectEqualStrings("$HOME;rm", r[4]);
    try std.testing.expectError(error.UnclosedQuote, split(arena.allocator(), "a \"b"));
}
