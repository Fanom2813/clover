//! Clover's motion: short, nearly critically damped springs and fades.
//! Nothing moves on hover and nothing grows or shrinks: controls answer
//! with color and opacity only. nanoui steps a value only while it is still
//! moving, so a settled screen draws no frames, and under Reduce Motion
//! every value is its target at once.
//!
//! The loaders (`spinner`, `breathe`) are animated by the GPU from the last
//! frame's geometry (nanoui's `spin` and `pulse`): while they run, the view
//! is not rebuilt or laid out again.
const std = @import("std");
const ui = @import("nanoui").ui;

const quick: ui.Spring = .{ .response = 0.16, .damping = 0.9 };
const soft: ui.Spring = .{ .response = 0.24, .damping = 0.86 };
const salt_enter = 0x454e54;
const salt_press = 0x505253;
const salt_nudge = 0x4e5547;
const salt_reveal = 0x52564c;

/// Fades `d` in while it rises `rise` points, the first time it is drawn.
pub fn enter(c: *ui.Context, d: ui.Div, rise: f32) void {
    const t = ui.springFrom(c, d.id(), salt_enter, 0, 1, soft);
    if (t >= 0.999) return;
    _ = d.opacity(@min(t, 1)).offset(0, (1 - t) * rise);
}

/// As `enter`, growing from just under full size (a panel opening).
pub fn pop(c: *ui.Context, d: ui.Div) void {
    const t = ui.springFrom(c, d.id(), salt_enter, 0, 1, soft);
    if (t >= 0.999) return;
    _ = d.opacity(@min(t, 1)).scale(0.97 + 0.03 * t);
}

/// Has `enter` or `pop` play again on the box with this id.
pub fn replay(c: *ui.Context, id: u64) void {
    ui.jump(c, id, salt_enter, 0);
}

/// A control dims a little while held down. It neither moves nor changes
/// size: the hover fill (nanoui's `hover`) already says it is live.
pub fn press(c: *ui.Context, d: ui.Div) void {
    const held = d.interaction().pressed;
    const t = ui.spring(c, d.id(), salt_press, if (held) 1 else 0, quick);
    if (t > 0.001) _ = d.opacity(1 - 0.22 * t);
}

/// Something that went wrong arrives with one small sideways shake, then
/// is still. Plays once, the first time the box is drawn.
pub fn nudge(c: *ui.Context, d: ui.Div) void {
    const t = ui.springFrom(c, d.id(), salt_nudge, 0, 1, .{ .response = 0.42, .damping = 1 });
    if (t >= 0.999) return;
    const shake = @sin(t * 3 * std.math.pi) * (1 - t) * 5;
    _ = d.offset(shake, 0);
}

/// 0 hidden to 1 shown, fading as T3 Code's hover-revealed actions do. The
/// box keeps its room either way, so nothing around it moves.
pub fn reveal(c: *ui.Context, d: ui.Div, show: bool) f32 {
    const t = ui.tween(c, d.id(), salt_reveal, if (show) 1 else 0, 0.15, .ease_out);
    if (t < 0.999) _ = d.opacity(t);
    return t;
}

const salt_fold = 0x464c44;
const salt_turn = 0x54524e;
const salt_slide = 0x534c44;
const salt_fill = 0x46494c;

/// 0 closed to 1 open, over T3 Code's 200 ms.
fn progress(c: *ui.Context, id: u64, salt: u32, open: bool) f32 {
    return ui.tween(c, id, salt, if (open) 1 else 0, 0.2, .ease_out);
}

/// A section whose height eases open and shut:
///
///     if (anim.fold(c, "key", open)) |f| { defer f.end(); ... }
pub const Fold = struct {
    outer: ui.Div,
    inner: ui.Div,

    pub fn end(f: Fold) void {
        f.inner.end();
        f.outer.end();
    }
};

pub fn fold(c: *ui.Context, key: []const u8, open: bool) ?Fold {
    // Asked for while shut too, so that opening starts from nothing.
    const t = progress(c, c.peekId(key), salt_fold, open);
    if (t <= 0.001 and !open) return null;
    ui.key(c, key);
    const outer = ui.div(c).column().wFull().clip();
    const inner = ui.div(c).column().wFull();
    if (t < 0.999) {
        const full = if (c.rects.get(inner.id())) |r| r.h else 0;
        _ = outer.h(full * t).opacity(t);
    }
    return .{ .outer = outer, .inner = inner };
}

/// A chevron that turns a quarter as its section opens.
pub fn chevron(c: *ui.Context, open: bool, size: f32, color: ui.Color) void {
    const d = ui.div(c).size(size + 2, size + 2).center();
    defer d.end();
    const t = progress(c, d.id(), salt_turn, open);
    _ = d.rotate(t * std.math.pi / 2.0);
    ui.icon(c, "chevron.right", .{ .size = size, .color = color });
}

/// How much of a side panel shows, as it slides in or out.
pub fn slide(c: *ui.Context, key: []const u8, open: bool) f32 {
    return progress(c, c.peekId(key), salt_slide, open);
}

/// A color that eases to `to` (a send button readying as text is typed).
pub fn fill(c: *ui.Context, d: ui.Div, on: bool, off_color: ui.Color, on_color: ui.Color) f32 {
    const t = ui.tween(c, d.id(), salt_fill, if (on) 1 else 0, 0.15, .ease_out);
    _ = d.bg(off_color.mix(on_color, t));
    return t;
}

/// An arc on a faint ring, turned by the GPU. Made of round boxes set close
/// enough to read as one stroke with round ends: nanoui's `spin` turns boxes
/// and glyphs, but not a canvas's lines (they are drawn where they are).
pub fn spinner(c: *ui.Context, size: f32, color: ui.Color) void {
    const box = ui.div(c).size(size, size);
    defer box.end();
    // One full turn a second, as macOS's own spinner.
    if (!c.reduce_motion) c.node(box.index).style.spin = 2 * std.math.pi;
    const width = @max(1.6, size * 0.14);
    const r = (size - width) / 2;
    // The track: a full ring, the same whichever way it turns.
    _ = c.leaf(.{
        .absolute = true,
        .width = .{ .px = size },
        .height = .{ .px = size },
        .radius = size / 2,
        .border_width = width,
        .border = color.alpha(color.a * 0.2),
    }, .none, null);
    // A third of the ring, its dots overlapping (each opaque, so the
    // overlaps do not show).
    const n = 12;
    for (0..n) |i| {
        const a = (2.0 * std.math.pi / 3.0) * @as(f32, @floatFromInt(i)) / (n - 1);
        _ = c.leaf(.{
            .absolute = true,
            .offset = .{ .x = size / 2 + r * @sin(a) - width / 2, .y = size / 2 - r * @cos(a) - width / 2 },
            .width = .{ .px = width },
            .height = .{ .px = width },
            .radius = width / 2,
            .background = color,
        }, .none, null);
    }
}

/// Fades the box between full and `low` opacity every `period` seconds,
/// and swells it by `swell` (0 for none): drawn by the GPU at 24 frames a
/// second, without building the view again.
pub fn breathe(c: *ui.Context, d: ui.Div, period: f32, low: f32, swell: f32) void {
    c.node(d.index).style.pulse = .{ .period = period, .scale_amp = swell, .alpha_low = low };
}
