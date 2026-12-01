//! The few controls Clover's screens share, in T3 Code's manner.
const std = @import("std");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const anim = @import("anim.zig");

pub const Context = ui.Context;

/// A square icon button, quiet until hovered.
pub fn iconButton(c: *Context, name: []const u8, hint: []const u8, active: bool) bool {
    const x = theme.extraOf(c);
    const d = ui.div(c).size(28, 28).center().rounded(8).hover(x.row_hover).control();
    defer d.end();
    anim.press(c, d);
    if (active) _ = d.bg(x.row_active);
    ui.icon(c, name, .{ .size = 14, .color = if (active) c.theme.text else c.theme.muted });
    c.addA11y(d.index, .button, hint, "", active, true);
    ui.tooltip(c, d.index, hint, .{});
    return d.clicked();
}

pub const Kind = enum { primary, secondary, ghost, danger };

pub fn button(c: *Context, label: []const u8, kind: Kind) bool {
    return iconTextButton(c, "", label, kind);
}

pub fn iconTextButton(c: *Context, icon: []const u8, label: []const u8, kind: Kind) bool {
    const th = c.theme;
    const x = theme.extraOf(c);
    const fg = switch (kind) {
        .primary => th.accent_text,
        .danger => th.danger,
        else => th.text,
    };
    var d = ui.div(c).row().h(30).px(12).gap(6).itemsCenter().justifyCenter().rounded(8).control();
    d = switch (kind) {
        .primary => d.bg(th.accent).hover(th.accent_hover),
        .secondary => d.border(th.border).hover(x.row_active),
        .ghost, .danger => d.hover(x.row_active),
    };
    defer d.end();
    anim.press(c, d);
    if (icon.len > 0) ui.icon(c, icon, .{ .size = 13, .color = fg });
    ui.text(c, label, .{ .size = 13, .weight = .medium, .color = fg });
    c.addA11y(d.index, .button, label, "", false, true);
    return d.clicked();
}

/// A small rounded label.
pub fn tag(c: *Context, label: []const u8, color: ui.Color) void {
    const d = ui.div(c).px(6).py(2).rounded(5).bg(color.alpha(0.14));
    defer d.end();
    ui.text(c, label, .{ .size = 11, .weight = .medium, .color = color });
}

/// A labelled single-line field in a bordered box.
pub fn field(c: *Context, buffer: *ui.TextBuffer, placeholder: []const u8, password: bool) ui.TextFieldResult {
    return ui.textField(c, buffer, .{ .placeholder = placeholder, .width = .fill, .size = 13, .password = password });
}

pub fn toggleRow(c: *Context, title: []const u8, detail: []const u8, value: *bool) bool {
    ui.key(c, title);
    const row = ui.div(c).row().wFull().gap(12).itemsCenter().py(8);
    defer row.end();
    {
        const col = ui.div(c).column().gap(2).grow();
        defer col.end();
        ui.text(c, title, .{ .size = 13, .weight = .medium });
        if (detail.len > 0) ui.text(c, detail, .{ .size = 12, .color = c.theme.muted, .wrap = true });
    }
    return ui.toggle(c, "", value);
}

/// A page's heading, in Geist Serif, over a line of explanation.
pub fn heading(c: *Context, title: []const u8, subtitle: []const u8) void {
    const col = ui.div(c).column().gap(4).wFull().pb(8);
    defer col.end();
    ui.text(c, title, .{ .size = 28, .family = theme.serif });
    ui.text(c, subtitle, .{ .size = 13, .color = c.theme.muted, .wrap = true });
}

pub fn section(c: *Context, title: []const u8) void {
    const d = ui.div(c).wFull().pt(14).pb(2);
    defer d.end();
    ui.text(c, title, .{ .size = 11, .weight = .semibold, .color = c.theme.muted, .tracking = 0.6 });
}

/// A scrolling settings page with its content centred in a readable column.
pub const Page = struct {
    scroll: ui.Div,
    column: ui.Div,

    pub fn begin(c: *Context, id: []const u8) Page {
        ui.key(c, id);
        const scroll = ui.div(c).column().sizeFull().itemsCenter().scrollY().px(24);
        ui.key(c, "column");
        const column = ui.div(c).column().wFull().maxW(760).gap(8).pt(12).pb(40);
        return .{ .scroll = scroll, .column = column };
    }

    pub fn end(p: Page) void {
        p.column.end();
        p.scroll.end();
    }
};

pub fn card(c: *Context) ui.Div {
    return ui.div(c).column().wFull().p(14).gap(8).rounded(12).border(c.theme.border).bg(c.theme.surface);
}

/// "1234" → "1.2k": counts that fit a table.
pub fn short(c: *Context, n: u64) []const u8 {
    const f: f64 = @floatFromInt(n);
    if (n >= 1_000_000_000) return c.print("{d:.1}B", .{f / 1e9});
    if (n >= 1_000_000) return c.print("{d:.1}M", .{f / 1e6});
    if (n >= 10_000) return c.print("{d:.0}k", .{f / 1e3});
    if (n >= 1_000) return c.print("{d:.1}k", .{f / 1e3});
    return c.print("{d}", .{n});
}

pub fn ago(c: *Context, then: i64, now: i64) []const u8 {
    const s = @max(0, now - then);
    if (s < 60) return "now";
    if (s < 3600) return c.print("{d}m", .{@divTrunc(s, 60)});
    if (s < 86400) return c.print("{d}h", .{@divTrunc(s, 3600)});
    return c.print("{d}d", .{@divTrunc(s, 86400)});
}

pub fn contains(haystack: []const u8, needle: []const u8) bool {
    return needle.len == 0 or std.ascii.findIgnoreCase(haystack, needle) != null;
}
