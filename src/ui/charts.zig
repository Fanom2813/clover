//! The charts the Usage screens draw: stacked bars by day, a sparkline, a
//! round gauge, and the colours that tell series apart.
const std = @import("std");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const data = @import("usage_data.zig");

/// Series colours: told apart by hue and, for colour-blind eyes, by
/// lightness too; the last is "Other".
pub fn color(c: *ui.Context, i: usize, name: []const u8) ui.Color {
    const dark = [_]u24{ 0x4c8dff, 0x2dd4bf, 0xf5a524, 0xc084fc, 0xfb7185 };
    const light = [_]u24{ 0x2563eb, 0x0d9488, 0xd97706, 0x9333ea, 0xe11d48 };
    if (std.mem.eql(u8, name, "Other")) return theme.extraOf(c).faint;
    const set = if (c.theme.dark) dark else light;
    return .hex(set[i % set.len]);
}

/// A dot and a name for each series, with its total.
pub fn legend(c: *ui.Context, s: data.Summary) void {
    const row = ui.div(c).row().wFull().gap(14).itemsCenter();
    defer row.end();
    for (s.series, 0..) |x, i| {
        ui.key(c, x.name);
        const item = ui.div(c).row().gap(6).itemsCenter().minW(0);
        defer item.end();
        ui.div(c).size(8, 8).rounded(2).bg(color(c, i, x.name)).end();
        ui.text(c, x.name, .{ .size = 12, .color = c.theme.muted, .truncate = .ellipsis });
        ui.text(c, widgets.short(c, x.sum.of(s.metric)), .{ .size = 12, .family = theme.mono, .color = c.theme.text });
    }
}

/// What a bar's tooltip shows. Drawn after the view has returned
/// (`tooltip.flush`), so it holds its own copy of the summary in the frame
/// arena, never a pointer to the caller's local: that was gone by then.
const Tip = struct { s: data.Summary, day: usize };

fn drawTip(t: *const Tip, c: *ui.Context) void {
    const col = ui.div(c).column().gap(4).minW(140);
    defer col.end();
    var buf: [16]u8 = undefined;
    ui.text(c, c.print("{s}", .{data.dayName(&buf, t.s.first + @as(i32, @intCast(t.day)))}), .{ .size = 11.5, .weight = .medium });
    for (t.s.series, 0..) |x, i| {
        const v = x.values[t.day];
        if (v == 0) continue;
        ui.keyInt(c, i);
        const row = ui.div(c).row().wFull().gap(6).itemsCenter();
        defer row.end();
        ui.div(c).size(7, 7).rounded(2).bg(color(c, i, x.name)).end();
        ui.text(c, x.name, .{ .size = 11.5, .color = c.theme.muted });
        ui.spacer(c);
        ui.text(c, widgets.short(c, v), .{ .size = 11.5, .family = theme.mono });
    }
    if (t.s.daily[t.day] == 0) ui.text(c, "Nothing sent", .{ .size = 11.5, .color = c.theme.muted });
}

/// Bars by day, each stacked by series, on a scale with three lines. The
/// pointer over a day shows its figures.
pub fn bars(c: *ui.Context, s: *const data.Summary, height: f32) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const top = data.niceCeiling(s.peak());
    const gap: f32 = if (s.days > 45) 1 else if (s.days > 20) 3 else 6;
    const body = ui.div(c).row().wFull().gap(8);
    defer body.end();
    {
        // The scale, at the top, middle and foot of the bars.
        const scale = ui.div(c).column().w(34).h(height).justifyBetween().itemsEnd();
        defer scale.end();
        for ([_]u64{ top, top / 2, 0 }, 0..) |v, i| {
            ui.keyInt(c, i);
            ui.text(c, widgets.short(c, v), .{ .size = 10, .family = theme.mono, .color = x.faint });
        }
    }
    const right = ui.div(c).column().grow().minW(0).gap(6);
    defer right.end();
    {
        const plot = ui.div(c).row().wFull().h(height).gap(gap).itemsEnd();
        defer plot.end();
        for (0..3) |i| {
            ui.keyInt(c, 100 + i);
            const y = (height - 1) * @as(f32, @floatFromInt(i)) / 2;
            ui.div(c).absolute().offset(0, y).wFull().h(1).bg(if (i == 2) th.border else th.border.alpha(th.border.a * 0.6)).end();
        }
        for (0..s.days) |d| {
            ui.keyInt(c, d);
            const day = ui.div(c).column().grow().hFull().justifyEnd().rounded(3).hover(x.row_hover);
            defer day.end();
            // Biggest series at the foot, as the legend reads.
            var i = s.series.len;
            var first = true;
            while (i > 0) {
                i -= 1;
                const v = s.series[i].values[d];
                if (v == 0) continue;
                const h = @max(1.5, (height - 2) * @as(f32, @floatFromInt(v)) / @as(f32, @floatFromInt(top)));
                ui.keyInt(c, 1000 + i);
                ui.div(c).wFull().h(h).rounded(if (first) 2 else 0).bg(color(c, i, s.series[i].name)).end();
                first = false;
            }
            const tip = c.alloc().create(Tip) catch continue;
            tip.* = .{ .s = s.*, .day = d };
            ui.tooltipWith(c, day.index, @as(*const Tip, tip), drawTip, .{});
        }
    }
    {
        // First, middle and last days under the bars.
        const dates = ui.div(c).row().wFull().justifyBetween();
        defer dates.end();
        for ([_]usize{ 0, s.days / 2, s.days - 1 }, 0..) |d, i| {
            ui.keyInt(c, i);
            var buf: [16]u8 = undefined;
            const name = if (d == s.days - 1) "Today" else c.print("{s}", .{data.dayName(&buf, s.first + @as(i32, @intCast(d)))});
            ui.text(c, name, .{ .size = 10.5, .family = theme.mono, .color = x.faint });
        }
    }
}

/// A small line of daily values with its area tinted, for a table row.
pub fn sparkline(c: *ui.Context, values: []const u64, tint: ui.Color, w: f32, h: f32) void {
    const cv = ui.canvas(c, .{ .width = .{ .px = w }, .height = .{ .px = h } });
    if (values.len < 2) return;
    var top: u64 = 1;
    for (values) |v| top = @max(top, v);
    const pts = c.alloc().alloc(ui.Point, values.len + 2) catch return;
    const step = (w - 2) / @as(f32, @floatFromInt(values.len - 1));
    for (values, 0..) |v, i| pts[i] = .{
        .x = 1 + step * @as(f32, @floatFromInt(i)),
        .y = h - 1.5 - (h - 3) * @as(f32, @floatFromInt(v)) / @as(f32, @floatFromInt(top)),
    };
    pts[values.len] = .{ .x = w - 1, .y = h };
    pts[values.len + 1] = .{ .x = 1, .y = h };
    cv.fill(pts, tint.alpha(0.14));
    cv.polyline(pts[0..values.len], .{ .width = 1.5, .color = tint });
}

/// A ring filled clockwise from the top to `share` (0…1), its figure in
/// the middle.
pub fn gauge(c: *ui.Context, share: f32, tint: ui.Color, size: f32, label: []const u8) void {
    const box = ui.div(c).size(size, size);
    defer box.end();
    const cv = ui.canvas(c, .{ .width = .{ .px = size }, .height = .{ .px = size } });
    const width: f32 = 5;
    const r = size / 2 - width / 2 - 1;
    const mid: ui.Point = .{ .x = size / 2, .y = size / 2 };
    cv.ring(mid, r + width / 2, width, c.theme.track);
    const f = std.math.clamp(share, 0, 1);
    if (f > 0.001) {
        const n: usize = @max(2, @as(usize, @intFromFloat(f * 64)) + 1);
        const pts = c.alloc().alloc(ui.Point, n) catch return;
        for (pts, 0..) |*p, i| {
            const a = -std.math.pi / 2.0 + 2 * std.math.pi * f * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n - 1));
            p.* = .{ .x = mid.x + r * @cos(a), .y = mid.y + r * @sin(a) };
        }
        cv.polyline(pts, .{ .width = width, .color = tint });
    }
    const middle = ui.div(c).absolute().offset(0, 0).size(size, size).center();
    defer middle.end();
    ui.text(c, label, .{ .size = 11, .family = theme.mono, .weight = .medium });
}

/// The colour of a share used: calm, then amber past 70%, red past 90%.
pub fn levelColor(c: *ui.Context, share: f32) ui.Color {
    if (share >= 0.9) return c.theme.danger;
    if (share >= 0.7) return theme.extraOf(c).warning;
    return c.theme.accent;
}
