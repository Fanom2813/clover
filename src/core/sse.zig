//! Server-sent events, fed in whatever pieces the network delivers.
const std = @import("std");

pub const Parser = struct {
    line: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,

    pub fn deinit(p: *Parser, gpa: std.mem.Allocator) void {
        p.line.deinit(gpa);
        p.data.deinit(gpa);
    }

    /// Calls `on_event(ctx, data)` for each complete event in the bytes.
    pub fn feed(p: *Parser, gpa: std.mem.Allocator, bytes: []const u8, ctx: anytype, comptime on_event: fn (@TypeOf(ctx), []const u8) anyerror!void) !void {
        var rest = bytes;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            if (nl > max_event - p.line.items.len) return error.EventTooLarge;
            try p.line.appendSlice(gpa, rest[0..nl]);
            rest = rest[nl + 1 ..];
            const line = std.mem.trimEnd(u8, p.line.items, "\r");
            if (line.len == 0) {
                if (p.data.items.len > 0) {
                    try on_event(ctx, p.data.items);
                    p.data.clearRetainingCapacity();
                }
            } else if (std.mem.startsWith(u8, line, "data:")) {
                var v = line[5..];
                if (v.len > 0 and v[0] == ' ') v = v[1..];
                if (v.len + @as(usize, @intFromBool(p.data.items.len > 0)) > max_event - p.data.items.len) return error.EventTooLarge;
                if (p.data.items.len > 0) try p.data.append(gpa, '\n');
                try p.data.appendSlice(gpa, v);
            }
            p.line.clearRetainingCapacity();
            if (p.data.items.len > max_event) return error.EventTooLarge;
        }
        if (rest.len > max_event - p.line.items.len) return error.EventTooLarge;
        try p.line.appendSlice(gpa, rest);
        if (p.line.items.len > max_event) return error.EventTooLarge;
    }

    const max_event = 4 << 20;
};

test "events split across reads, CRLF and comments" {
    const gpa = std.testing.allocator;
    var p: Parser = .{};
    defer p.deinit(gpa);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    const S = struct {
        fn on(out: *std.ArrayList(u8), d: []const u8) anyerror!void {
            try out.appendSlice(std.testing.allocator, d);
            try out.append(std.testing.allocator, '|');
        }
    };
    const stream = ": ping\r\n\r\ndata: {\"a\":1}\r\n\r\ndata: one\ndata: two\n\ndata: [DONE]\n\n";
    for (stream) |b| try p.feed(gpa, &.{b}, &got, S.on);
    try std.testing.expectEqualStrings("{\"a\":1}|one\ntwo|[DONE]|", got.items);
}

test "oversized terminated and unterminated lines are rejected before allocation" {
    const S = struct {
        fn event(_: void, _: []const u8) anyerror!void {}
    };
    const bytes = try std.testing.allocator.alloc(u8, Parser.max_event + 2);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, ':');
    for ([_]bool{ false, true }) |newline| {
        var p: Parser = .{};
        defer p.deinit(std.testing.allocator);
        bytes[bytes.len - 1] = if (newline) '\n' else ':';
        try std.testing.expectError(error.EventTooLarge, p.feed(std.testing.allocator, bytes, {}, S.event));
        try std.testing.expectEqual(0, p.line.capacity);
    }
}
