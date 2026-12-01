//! Clover's motion: short, nearly critically damped springs. nanoui steps
//! them only while a value is still moving, so a settled screen draws no
//! frames, and under Reduce Motion every value is its target at once.
const std = @import("std");
const ui = @import("nanoui").ui;

const quick: ui.Spring = .{ .response = 0.16, .damping = 0.9 };
const soft: ui.Spring = .{ .response = 0.24, .damping = 0.86 };
const salt_enter = 0x454e54;
const salt_press = 0x505253;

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
    _ = d.opacity(@min(t, 1)).scale(0.96 + 0.04 * t);
}

/// Has `enter` or `pop` play again on the box with this id.
pub fn replay(c: *ui.Context, id: u64) void {
    ui.jump(c, id, salt_enter, 0);
}

/// A button gives a little while held down. Nothing changes size on hover.
pub fn press(c: *ui.Context, d: ui.Div) void {
    const held = d.interaction().pressed;
    const t = ui.spring(c, d.id(), salt_press, if (held) 1 else 0, quick);
    if (t > 0.001) _ = d.scale(1 - 0.06 * t);
}

const salt_fold = 0x464c44;
const salt_turn = 0x54524e;
const salt_slide = 0x534c44;
const salt_grow = 0x475257;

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

/// T3 Code's send button swells a touch under the pointer, and gives when
/// pressed. It is alone in its place, so nothing around it moves.
pub fn lift(c: *ui.Context, d: ui.Div, enabled: bool) void {
    const it = d.interaction();
    const target: f32 = if (!enabled) 1 else if (it.pressed) 0.95 else if (it.hovered) 1.06 else 1;
    const v = ui.spring(c, d.id(), salt_grow, target, quick);
    if (v != 1) _ = d.scale(v);
}
