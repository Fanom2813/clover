//! Display equations: RaTeX (Rust, behind `native/math`) lays the LaTeX out
//! and this draws its glyphs, rules and paths with nanoui.
//!
//! A layout is kept only while its equation is drawn: one that was not drawn
//! in the last frame is freed.
const std = @import("std");
const ui = @import("nanoui").ui;

const gpa = std.heap.c_allocator;

const Color = struct { r: f32, g: f32, b: f32, a: f32 };
// `native/math`: null when RaTeX cannot read the source, or panics.
extern fn clover_math_layout(latex: [*]const u8, len: usize) ?[*:0]u8;
extern fn clover_math_free(json: ?[*:0]u8) void;

/// Longer sources are shown as written.
const max_source = 4096;

/// KaTeX's fonts, by the names RaTeX gives them.
const faces = [_][]const u8{
    "AMS-Regular",      "Caligraphic-Bold",  "Caligraphic-Regular", "Fraktur-Bold",
    "Fraktur-Regular",  "Main-Bold",         "Main-BoldItalic",     "Main-Italic",
    "Main-Regular",     "Math-BoldItalic",   "Math-Italic",         "SansSerif-Bold",
    "SansSerif-Italic", "SansSerif-Regular", "Script-Regular",      "Size1-Regular",
    "Size2-Regular",    "Size3-Regular",     "Size4-Regular",       "Typewriter-Regular",
};

var registered = false;

fn registerFonts() void {
    if (registered) return;
    registered = true;
    inline for (faces) |face| ui.registerFontFace(gpa, .{ .family = "ktx-" ++ face, .bytes = @embedFile("ktx-" ++ face) }) catch
        std.log.warn("math font {s} could not be registered", .{face});
}

/// RaTeX's JSON items: one struct for all four kinds.
const Item = struct {
    type: []const u8,
    x: f32 = 0,
    y: f32 = 0,
    scale: f32 = 1,
    font: []const u8 = "",
    char_code: u32 = 0,
    width: f32 = 0,
    height: f32 = 0,
    thickness: f32 = 0,
    dashed: bool = false,
    fill: bool = true,
    commands: []const Command = &.{},
    color: ?Color = null,
};
const Command = struct { type: []const u8, x: f32 = 0, y: f32 = 0, x1: f32 = 0, y1: f32 = 0, x2: f32 = 0, y2: f32 = 0 };
const List = struct { width: f32, height: f32, depth: f32, items: []const Item };

/// What is drawn, in ems from the equation's top left.
const Op = struct {
    color: ?ui.Color,
    shape: union(enum) {
        glyph: struct { x: f32, y: f32, scale: f32, family: []const u8, utf8: []const u8 },
        rect: struct { x: f32, y: f32, w: f32, h: f32 },
        dashes: struct { x: f32, y: f32, w: f32, thickness: f32 },
        path: struct { points: []const ui.Point, fill: bool },
    },
};

const Equation = struct {
    arena: std.heap.ArenaAllocator,
    width: f32 = 0,
    height: f32 = 0,
    /// Null when RaTeX could not read the source.
    ops: ?[]const Op = null,
    window: *const ui.Context,
    frame: u64,
};

var kept: std.AutoHashMapUnmanaged(u64, Equation) = .empty;
var swept: struct { window: ?*const ui.Context = null, frame: u64 = 0 } = .{};

/// Frees the equations `c`'s window did not draw in its last frame. Call once
/// where Markdown is drawn, equations or not.
pub fn sweep(c: *const ui.Context) void {
    if (swept.window == c and swept.frame == c.frame) return;
    swept = .{ .window = c, .frame = c.frame };
    var stale: [64]u64 = undefined;
    while (true) {
        var n: usize = 0;
        var it = kept.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.window != c or e.value_ptr.frame + 1 >= c.frame) continue;
            stale[n] = e.key_ptr.*;
            n += 1;
            if (n == stale.len) break;
        }
        for (stale[0..n]) |key| {
            var gone = kept.fetchRemove(key).?.value;
            gone.arena.deinit();
        }
        if (n < stale.len) break;
    }
    if (kept.count() == 0) kept.clearAndFree(gpa);
}

/// Frees every layout (tests).
pub fn reset() void {
    var it = kept.valueIterator();
    while (it.next()) |e| e.arena.deinit();
    kept.clearAndFree(gpa);
    swept = .{};
}

pub fn count() usize {
    return kept.count();
}

fn colorOf(color: ?Color) ?ui.Color {
    const v = color orelse return null;
    // Black is the default asked for: draw it in the theme's text color.
    if (v.r == 0 and v.g == 0 and v.b == 0 and v.a == 1) return null;
    return .{ .r = v.r, .g = v.g, .b = v.b, .a = v.a };
}

/// A path's curves as short straight lines, one polygon for each `MoveTo`.
fn flatten(a: std.mem.Allocator, ops: *std.ArrayList(Op), item: Item) !void {
    var points: std.ArrayList(ui.Point) = .empty;
    const steps = 8;
    for (item.commands) |cmd| {
        const end: ui.Point = .{ .x = item.x + cmd.x, .y = item.y + cmd.y };
        const from = points.getLastOrNull() orelse end;
        if (std.mem.eql(u8, cmd.type, "MoveTo")) {
            if (points.items.len > 1) try ops.append(a, .{ .color = colorOf(item.color), .shape = .{ .path = .{ .points = try points.toOwnedSlice(a), .fill = item.fill } } });
            points.clearRetainingCapacity();
            try points.append(a, end);
        } else if (std.mem.eql(u8, cmd.type, "LineTo")) {
            try points.append(a, end);
        } else if (std.mem.eql(u8, cmd.type, "CubicTo") or std.mem.eql(u8, cmd.type, "QuadTo")) {
            const cubic = cmd.type[0] == 'C';
            const p1: ui.Point = .{ .x = item.x + cmd.x1, .y = item.y + cmd.y1 };
            const p2: ui.Point = .{ .x = item.x + cmd.x2, .y = item.y + cmd.y2 };
            for (1..steps + 1) |i| {
                const t = @as(f32, @floatFromInt(i)) / steps;
                const u = 1 - t;
                try points.append(a, if (cubic) .{
                    .x = u * u * u * from.x + 3 * u * u * t * p1.x + 3 * u * t * t * p2.x + t * t * t * end.x,
                    .y = u * u * u * from.y + 3 * u * u * t * p1.y + 3 * u * t * t * p2.y + t * t * t * end.y,
                } else .{
                    .x = u * u * from.x + 2 * u * t * p1.x + t * t * end.x,
                    .y = u * u * from.y + 2 * u * t * p1.y + t * t * end.y,
                });
            }
        } else if (std.mem.eql(u8, cmd.type, "Close") and points.items.len > 0 and !item.fill) {
            try points.append(a, points.items[0]);
        }
    }
    if (points.items.len > 1) try ops.append(a, .{ .color = colorOf(item.color), .shape = .{ .path = .{ .points = try points.toOwnedSlice(a), .fill = item.fill } } });
}

fn layOut(a: std.mem.Allocator, scratch: std.mem.Allocator, source: []const u8, out: *Equation) !void {
    const result = clover_math_layout(source.ptr, source.len) orelse return;
    defer clover_math_free(result);
    const json = std.mem.span(result);
    const list = try std.json.parseFromSliceLeaky(List, scratch, json, .{ .ignore_unknown_fields = true });
    var ops: std.ArrayList(Op) = .empty;
    for (list.items) |item| {
        const color = colorOf(item.color);
        if (std.mem.eql(u8, item.type, "GlyphPath")) {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(std.math.cast(u21, item.char_code) orelse continue, &buf) catch continue;
            // A face this does not have (`CJK-Regular`) is left to the system.
            const family: []const u8 = for (faces) |face| {
                if (std.mem.eql(u8, face, item.font)) break try std.fmt.allocPrint(a, "ktx-{s}", .{face});
            } else "system-ui";
            try ops.append(a, .{ .color = color, .shape = .{ .glyph = .{ .x = item.x, .y = item.y, .scale = item.scale, .family = family, .utf8 = try a.dupe(u8, buf[0..n]) } } });
        } else if (std.mem.eql(u8, item.type, "Line")) {
            // `y` is the line's middle.
            try ops.append(a, .{ .color = color, .shape = if (item.dashed)
                .{ .dashes = .{ .x = item.x, .y = item.y, .w = item.width, .thickness = item.thickness } }
            else
                .{ .rect = .{ .x = item.x, .y = item.y - item.thickness / 2, .w = item.width, .h = item.thickness } } });
        } else if (std.mem.eql(u8, item.type, "Rect")) {
            try ops.append(a, .{ .color = color, .shape = .{ .rect = .{ .x = item.x, .y = item.y, .w = item.width, .h = item.height } } });
        } else if (std.mem.eql(u8, item.type, "Path")) {
            try flatten(a, &ops, item);
        }
    }
    out.width = list.width;
    out.height = list.height + list.depth;
    out.ops = ops.items;
}

fn equationOf(c: *ui.Context, source: []const u8) ?*const Equation {
    const key = std.hash.Wyhash.hash(0, source);
    const slot = kept.getOrPut(gpa, key) catch return null;
    if (!slot.found_existing) {
        slot.value_ptr.* = .{ .arena = .init(gpa), .window = c, .frame = c.frame };
        // A failure is kept too, so it is not tried again each frame.
        layOut(slot.value_ptr.arena.allocator(), c.alloc(), source, slot.value_ptr) catch {};
    }
    slot.value_ptr.window = c;
    slot.value_ptr.frame = c.frame;
    return slot.value_ptr;
}

/// `source` typeset at `size` points. False when it cannot be, so the caller
/// can show it as written.
pub fn view(c: *ui.Context, source: []const u8, size: f32) bool {
    if (source.len == 0 or source.len > max_source) return false;
    registerFonts();
    const eq = equationOf(c, source) orelse return false;
    const ops = eq.ops orelse return false;
    const pad: f32 = 3;
    const w = eq.width * size + pad * 2;
    const h = eq.height * size + pad * 2;
    const outer = ui.div(c).w(w).h(h);
    defer outer.end();
    {
        const layer = ui.div(c).absolute();
        defer layer.end();
        const canvas = ui.canvas(c, .{ .width = .{ .px = w }, .height = .{ .px = h } });
        for (ops) |op| {
            const color = op.color orelse c.theme.text;
            switch (op.shape) {
                .glyph => {},
                .rect => |r| canvas.rect(.{ .x = pad + r.x * size, .y = pad + r.y * size, .w = r.w * size, .h = @max(1, r.h * size) }, color, 0),
                .dashes => |d| canvas.line(.{ .x = pad + d.x * size, .y = pad + d.y * size }, .{ .x = pad + (d.x + d.w) * size, .y = pad + d.y * size }, .{ .width = @max(1, d.thickness * size), .color = color, .dash = .{ 3, 3 } }),
                .path => |p| {
                    const points = c.alloc().alloc(ui.Point, p.points.len) catch continue;
                    for (p.points, points) |from, *to| to.* = .{ .x = pad + from.x * size, .y = pad + from.y * size };
                    if (p.fill) canvas.fill(points, color) else canvas.polyline(points, .{ .width = 1, .color = color });
                },
            }
        }
    }
    for (ops, 0..) |op, i| {
        const g = switch (op.shape) {
            .glyph => |g| g,
            else => continue,
        };
        ui.keyInt(c, i);
        const style: ui.TextStyle = .{ .size = size * g.scale, .family = g.family, .color = op.color };
        // RaTeX gives the baseline; a text box starts an ascent above it.
        const d = ui.div(c).absolute().offset(pad + g.x * size, pad + g.y * size - c.text.font(style).ascent);
        defer d.end();
        ui.text(c, g.utf8, style);
    }
    return true;
}
