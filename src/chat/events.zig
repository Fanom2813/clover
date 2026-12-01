//! What the generating thread tells the UI. Each event owns its strings.
const std = @import("std");
const history = @import("../core/history.zig");

pub const TaskKind = enum { discover, account, sign_in, probe, refresh };

pub const Event = union(enum) {
    /// A request went out to this provider and model.
    started: struct { provider: []const u8, model: []const u8 },
    content: []const u8,
    reasoning: []const u8,
    /// Something worth showing: a failover, a wait.
    notice: []const u8,
    /// An installed agent began or finished a step (matched by its id).
    step: history.Step,
    /// A tool wants to run; answered with `Engine.decide`.
    approval: struct { title: []const u8, detail: []const u8 },
    /// A command wrote something or ended.
    shells,
    /// A finished message to keep.
    message: history.Message,
    /// Background work (not a turn) finished.
    task: struct { kind: TaskKind, id: []const u8, ok: bool, text: []const u8 },
    /// The turn ended; `err` is why, if it did not end well.
    done: struct { err: []const u8 = "" },
};

pub const Owned = struct {
    arena: std.heap.ArenaAllocator,
    event: Event,
    text: std.ArrayList(u8) = .empty,
};

pub const Queue = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    items: std.ArrayList(Owned) = .empty,
    spare: std.ArrayList(Owned) = .empty,
    bytes: usize = 0,
    failed: std.atomic.Value(bool) = .init(false),

    /// Called from the pushing thread when the queue stops being empty.
    wake: *const fn (*anyopaque) void,
    wake_ctx: *anyopaque,

    pub const max_bytes = 32 << 20;

    pub fn deinit(q: *Queue) void {
        for (q.items.items) |*o| o.arena.deinit();
        q.items.deinit(q.gpa);
        q.spare.deinit(q.gpa);
    }

    pub fn push(q: *Queue, event: Event) void {
        q.mutex.lockUncancelable(q.io);
        const was_empty = q.items.items.len == 0;
        defer {
            q.mutex.unlock(q.io);
            if (was_empty or q.failed.load(.acquire)) q.wake(q.wake_ctx);
        }
        if (q.items.items.len >= 4096 or q.bytes >= max_bytes) {
            q.failed.store(true, .release);
            return;
        }
        const tag = std.meta.activeTag(event);
        if ((tag == .content or tag == .reasoning) and q.items.items.len > 0) {
            const tail = &q.items.items[q.items.items.len - 1];
            if (std.meta.activeTag(tail.event) == tag and tail.text.items.len < 64 << 10) {
                const text = if (tag == .content) event.content else event.reasoning;
                if (text.len > max_bytes - q.bytes) {
                    q.failed.store(true, .release);
                    return;
                }
                const before = tail.arena.queryCapacity();
                tail.text.appendSlice(tail.arena.allocator(), text) catch {
                    q.failed.store(true, .release);
                    return;
                };
                tail.event = if (tag == .content) .{ .content = tail.text.items } else .{ .reasoning = tail.text.items };
                q.bytes += tail.arena.queryCapacity() - before;
                return;
            }
        }
        var arena: std.heap.ArenaAllocator = .init(q.gpa);
        const copy = dupe(arena.allocator(), event) catch {
            arena.deinit();
            q.failed.store(true, .release);
            return;
        };
        if (arena.queryCapacity() > max_bytes - q.bytes) {
            arena.deinit();
            q.failed.store(true, .release);
            return;
        }
        const text: std.ArrayList(u8) = switch (copy) {
            .content, .reasoning => |t| .fromOwnedSlice(@constCast(t)),
            else => .empty,
        };
        q.items.append(q.gpa, .{ .arena = arena, .event = copy, .text = text }) catch {
            arena.deinit();
            q.failed.store(true, .release);
            return;
        };
        q.bytes += arena.queryCapacity();
    }

    pub fn recycle(q: *Queue, batch: *std.ArrayList(Owned)) void {
        batch.clearRetainingCapacity();
        q.mutex.lockUncancelable(q.io);
        defer q.mutex.unlock(q.io);
        q.spare.deinit(q.gpa);
        q.spare = batch.*;
        batch.* = .empty;
    }

    /// Takes everything queued; the caller frees each arena.
    pub fn take(q: *Queue) std.ArrayList(Owned) {
        q.mutex.lockUncancelable(q.io);
        defer q.mutex.unlock(q.io);
        const out = q.items;
        q.items = q.spare;
        q.spare = .empty;
        q.bytes = 0;
        return out;
    }
};

/// A deep copy of plain data: slices, structs and unions of them.
pub fn dupe(a: std.mem.Allocator, value: anytype) !@TypeOf(value) {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size != .slice) @compileError("only slices can be copied");
            const out = try a.alloc(p.child, value.len);
            for (value, out) |v, *o| o.* = try dupe(a, v);
            return out;
        },
        .@"struct" => |s| {
            var out: T = undefined;
            inline for (s.field_names) |f| @field(out, f) = try dupe(a, @field(value, f));
            return out;
        },
        .@"union" => switch (value) {
            inline else => |v, tag| return @unionInit(T, @tagName(tag), try dupe(a, v)),
        },
        .optional => return if (value) |v| try dupe(a, v) else null,
        else => return value,
    }
}

test "events are copied whole" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var text = [_]u8{ 'h', 'i' };
    const e = try dupe(arena.allocator(), Event{ .message = .{ .role = .assistant, .content = &text, .calls = &.{.{ .id = "1", .name = "n", .arguments = &text }} } });
    text[0] = 'x';
    try std.testing.expectEqualStrings("hi", e.message.content);
    try std.testing.expectEqualStrings("hi", e.message.calls[0].arguments);
}

test "text coalesces in order, queue storage is recycled and overflow is visible" {
    const S = struct {
        fn wake(_: *anyopaque) void {}
    };
    var ctx: u8 = 0;
    var q: Queue = .{ .gpa = std.testing.allocator, .io = std.testing.io, .wake = S.wake, .wake_ctx = &ctx };
    defer q.deinit();
    q.push(.{ .content = "a" });
    q.push(.{ .content = "b" });
    q.push(.{ .reasoning = "c" });
    q.push(.{ .content = "d" });
    var batch = q.take();
    try std.testing.expectEqual(3, batch.items.len);
    try std.testing.expectEqualStrings("ab", batch.items[0].event.content);
    try std.testing.expectEqualStrings("c", batch.items[1].event.reasoning);
    try std.testing.expectEqualStrings("d", batch.items[2].event.content);
    for (batch.items) |*o| o.arena.deinit();
    q.recycle(&batch);
    _ = q.take(); // Moves spare capacity back into the producer.
    try std.testing.expect(q.items.capacity > 0);
    q.bytes = Queue.max_bytes;
    q.push(.{ .content = "overflow" });
    try std.testing.expect(q.failed.load(.acquire));
    try std.testing.expectEqual(0, q.items.items.len);
}
