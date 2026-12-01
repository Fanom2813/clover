//! Isolated streaming benchmark. No UI, network, files, or agent processes.
const std = @import("std");
const Answer = @import("providers/openai.zig").Answer;
const A = std.mem.Allocator;
const Stats = struct {
    child: A = std.heap.c_allocator,
    allocations: usize = 0,
    grows: usize = 0,
    live: usize = 0,
    peak: usize = 0,
    fn allocator(s: *Stats) A {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn changed(s: *Stats, old: usize, new: usize) void {
        s.live = s.live - old + new;
        s.peak = @max(s.peak, s.live);
    }
    fn alloc(p: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const s: *Stats = @ptrCast(@alignCast(p));
        const result = s.child.rawAlloc(n, alignment, ra) orelse return null;
        s.allocations += 1;
        s.changed(0, n);
        return result;
    }
    fn resize(p: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const s: *Stats = @ptrCast(@alignCast(p));
        if (!s.child.rawResize(mem, alignment, n, ra)) return false;
        s.grows += 1;
        s.changed(mem.len, n);
        return true;
    }
    fn remap(p: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const s: *Stats = @ptrCast(@alignCast(p));
        const result = s.child.rawRemap(mem, alignment, n, ra) orelse return null;
        s.grows += 1;
        s.changed(mem.len, n);
        return result;
    }
    fn free(p: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const s: *Stats = @ptrCast(@alignCast(p));
        s.child.rawFree(mem, alignment, ra);
        s.changed(mem.len, 0);
    }
};
fn run(io: std.Io, measured: bool) !f64 {
    var stats: Stats = .{};
    var answer = Answer.init(stats.allocator());
    var needs_deinit = true;
    defer if (needs_deinit) answer.deinit();
    const chunk = "{\"choices\":[{\"delta\":{\"content\":\"word \"}}]}";
    const begin = std.Io.Timestamp.now(io, .awake).nanoseconds;
    for (0..100_000) |_| _ = try answer.event(chunk);
    const elapsed = @as(f64, @floatFromInt(std.Io.Timestamp.now(io, .awake).nanoseconds - begin)) / 1000 / 100_000;
    if (measured) std.debug.print("stream us/chunk={d:.3} allocations={d} grows={d} live={d} peak={d} text={d}\n", .{ elapsed, stats.allocations, stats.grows, stats.live, stats.peak, answer.content.items.len });
    answer.deinit();
    needs_deinit = false;
    if (stats.live != 0) return error.LeakedMemory;
    return elapsed;
}
pub fn main(init: std.process.Init) !void {
    _ = try run(init.io, false);
    var times: [7]f64 = undefined;
    for (&times) |*t| t.* = try run(init.io, true);
    std.mem.sort(f64, &times, {}, std.sort.asc(f64));
    std.debug.print("median us/chunk={d:.3}\n", .{times[3]});
}
