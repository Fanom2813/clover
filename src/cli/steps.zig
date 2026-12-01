//! The steps an installed agent reports while it works: begun and ended by
//! the agent's own id, kept with the answer and passed on as they change.
const std = @import("std");
const history = @import("../core/history.zig");
const Session = @import("cli.zig").Session;

/// How much of a step's output is kept: its end, where errors are.
const max_output = 16 << 10;

fn clipEnd(text: []const u8, n: usize) []const u8 {
    return if (text.len <= n) text else text[text.len - n ..];
}

fn clip(text: []const u8, n: usize) []const u8 {
    return text[0..@min(text.len, n)];
}

/// The agent began a step: `id` is its own name for it.
pub fn begin(s: *Session, key: []const u8, verb: []const u8, what: []const u8) !void {
    s.answer.acted = true;
    // The same id again (a protocol that repeats its start) is one step.
    for (s.answer.steps.items) |st| if (key.len > 0 and std.mem.eql(u8, st.id, key)) return;
    const step: history.Step = .{ .id = try s.arena.dupe(u8, key), .verb = verb, .what = try s.arena.dupe(u8, clip(what, 2000)) };
    try s.answer.steps.append(s.arena, step);
    s.sink.step(s.sink.ctx, step);
}

/// The step `id` ended, with what it gave back. One never begun is
/// begun here, as `verb` on `what`.
pub fn end(s: *Session, key: []const u8, verb: []const u8, what: []const u8, output: []const u8, failed: bool) !void {
    const i = for (s.answer.steps.items, 0..) |st, i| {
        if (std.mem.eql(u8, st.id, key)) break i;
    } else blk: {
        try s.begin(key, verb, what);
        break :blk s.answer.steps.items.len - 1;
    };
    const st = &s.answer.steps.items[i];
    st.output = try s.arena.dupe(u8, clipEnd(output, max_output));
    st.done = true;
    st.failed = failed;
    s.sink.step(s.sink.ctx, st.*);
}
