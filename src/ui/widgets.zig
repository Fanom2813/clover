//! The few controls Clover's screens share, in T3 Code's manner.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const theme = @import("theme.zig");
const anim = @import("anim.zig");

pub const Context = ui.Context;

/// Below this width the window is a phone's: the sidebar slides over.
pub const narrow = 640;

/// A square icon button, quiet until hovered.
pub fn iconButton(c: *Context, name: []const u8, hint: []const u8, active: bool) bool {
    return iconButtonSized(c, name, hint, active, 28);
}

pub fn iconButtonSized(c: *Context, name: []const u8, hint: []const u8, active: bool, side: f32) bool {
    const x = theme.extraOf(c);
    const d = ui.div(c).size(side, side).center().rounded(8).hover(x.row_hover).control();
    defer d.end();
    anim.press(c, d);
    if (active) _ = d.bg(x.row_active);
    const hovered = d.hovered();
    ui.icon(c, name, .{ .size = 14, .color = if (active or hovered) c.theme.text else c.theme.muted });
    c.addA11y(d.index, .button, hint, "", active, true);
    ui.tooltip(c, d.index, hint, .{});
    return d.clicked();
}

/// A key or chord shown as a hint, as "⌘K".
pub fn keyHint(c: *Context, label: []const u8) void {
    const x = theme.extraOf(c);
    const d = ui.div(c).px(5).h(18).center().rounded(5).border(c.theme.border);
    defer d.end();
    ui.text(c, label, .{ .size = 10.5, .family = theme.mono, .color = x.faint });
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
    var d = ui.div(c).row().h(30).px(12).gap(6).itemsCenter().justifyCenter().rounded(8).control().minW(0);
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

/// A search box as T3 Code's sidebar has it: a tinted pill with a glass,
/// a ring that eases in while typing, and a clear button once there is text.
pub fn search(c: *Context, buffer: *ui.TextBuffer, placeholder: []const u8) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    ui.key(c, "search");
    const pill = ui.div(c).row().wFull().h(32).px(10).gap(8).itemsCenter().rounded(8).bg(x.row_hover);
    defer pill.end();
    ui.icon(c, "magnifyingglass", .{ .size = 13, .color = th.muted });
    const r = ui.textField(c, buffer, .{ .placeholder = placeholder, .width = .fill, .size = 13, .bare = true });
    const t = ui.tween(c, pill.id(), 0x464f43, if (r.focused) 1 else 0, 0.15, .ease_out);
    if (t > 0.01) _ = pill.border(th.accent.alpha(0.55 * t));
    if (buffer.text().len > 0 and iconButtonSized(c, "xmark", "Clear search", false, 20)) buffer.clear();
}

pub fn toggleRow(c: *Context, title: []const u8, detail: []const u8, value: *bool) bool {
    ui.key(c, title);
    const line = ui.div(c).row().wFull().gap(12).itemsCenter().py(8);
    defer line.end();
    {
        const col = ui.div(c).column().gap(2).grow();
        defer col.end();
        ui.text(c, title, .{ .size = 13, .weight = .medium });
        if (detail.len > 0) ui.text(c, detail, .{ .size = 12, .color = c.theme.muted, .wrap = true });
    }
    return ui.toggle(c, "", value);
}

/// A page's opening line, in place of a heading (the title is already in
/// the bar above, as T3 Code's settings).
pub fn intro(c: *Context, text: []const u8) void {
    const d = ui.div(c).wFull().px(2).pb(4);
    defer d.end();
    ui.text(c, text, .{ .size = 13, .color = c.theme.muted, .wrap = true, .line_height = 19 });
}

/// A section's title, as T3 Code's: plain and semibold.
pub fn section(c: *Context, title: []const u8) void {
    _ = sectionWith(c, title, "", "");
}

/// A section's title with an action at its right end (an icon and a word,
/// such as "+ Add server"); true when the action was clicked.
pub fn sectionWith(c: *Context, title: []const u8, icon: []const u8, action: []const u8) bool {
    ui.key(c, title);
    const d = ui.div(c).row().wFull().pt(20).pb(2).pl(2).gap(8).itemsCenter();
    defer d.end();
    {
        const t = ui.div(c).column().grow().minW(0);
        defer t.end();
        ui.text(c, title, .{ .size = 14.5, .weight = .semibold, .truncate = .ellipsis });
    }
    if (action.len == 0) return false;
    return smallButton(c, icon, action);
}

/// A quiet button that fits a section's title line.
pub fn smallButton(c: *Context, icon: []const u8, label: []const u8) bool {
    const th = c.theme;
    const x = theme.extraOf(c);
    ui.key(c, label);
    const b = ui.div(c).row().h(26).px(8).gap(5).itemsCenter().rounded(7).hover(x.row_hover).control();
    defer b.end();
    anim.press(c, b);
    const fg = if (b.hovered()) th.text else th.muted;
    if (icon.len > 0) ui.icon(c, icon, .{ .size = 12, .color = fg });
    ui.text(c, label, .{ .size = 12.5, .weight = .medium, .color = fg });
    c.addA11y(b.index, .button, label, "", false, true);
    return b.clicked();
}

/// The card a section's rows sit in, ruled between them.
pub fn group(c: *Context) ui.Div {
    return ui.div(c).column().wFull().rounded(12).border(c.theme.border).bg(c.theme.surface).clip();
}

/// The line between rows of a group.
pub fn rule(c: *Context) void {
    ui.div(c).wFull().h(1).bg(c.theme.border).end();
}

pub const RowOptions = struct {
    detail: []const u8 = "",
    /// The detail is a command, a path or an id.
    mono: bool = false,
    first: bool = false,
    /// Lines of detail at most (0: all).
    lines: u8 = 0,
    /// A short state under the detail ("In use", "Downloading: 40%").
    status: []const u8 = "",
    status_color: ?ui.Color = null,
};

/// An open row of a group: put its controls in, then `end` it.
pub const Row = struct {
    outer: ui.Div,
    /// On a narrow window: the line of controls under the text.
    controls: ?ui.Div = null,

    pub fn end(r: Row) void {
        if (r.controls) |d| d.end();
        r.outer.end();
    }
};

/// One row of a group: its title and detail on the left, and its controls
/// on the right (on a line of their own under the text on a narrow window).
pub fn row(c: *Context, title: []const u8, o: RowOptions) Row {
    if (!o.first) rule(c);
    ui.key(c, title);
    const stacked = c.size.w < narrow;
    const r = if (stacked) ui.div(c).column().wFull().px(16).py(12).gap(10) else ui.div(c).row().wFull().px(16).py(12).gap(24).itemsCenter();
    {
        const col = ui.div(c).column().gap(3).grow().minW(0).wFull();
        defer col.end();
        ui.text(c, title, .{ .size = 13.5, .weight = .medium });
        if (o.detail.len > 0) ui.text(c, o.detail, .{ .size = 12, .color = c.theme.muted, .wrap = true, .line_height = 17, .family = if (o.mono) theme.mono else null, .max_lines = o.lines });
        if (o.status.len > 0) ui.text(c, o.status, .{ .size = 11.5, .family = theme.mono, .color = o.status_color orelse theme.extraOf(c).faint, .wrap = true });
    }
    if (!stacked) {
        // Controls keep to their size; the text takes what is left.
        const ctl = ui.div(c).row().gap(8).itemsCenter();
        return .{ .outer = r, .controls = ctl };
    }
    return .{ .outer = r, .controls = ui.div(c).row().wFull().gap(8).itemsCenter() };
}

/// A setting: a row whose detail explains it.
pub fn settingRow(c: *Context, title: []const u8, detail: []const u8, first: bool) Row {
    return row(c, title, .{ .detail = detail, .first = first });
}

/// What a group shows while it has nothing in it.
pub fn empty(c: *Context, icon: []const u8, title: []const u8, detail: []const u8) void {
    const x = theme.extraOf(c);
    const d = ui.div(c).column().wFull().itemsCenter().px(20).pt(28).pb(24).gap(6);
    defer d.end();
    {
        const mark = ui.div(c).size(36, 36).center().roundedFull().bg(x.row_hover);
        defer mark.end();
        ui.icon(c, icon, .{ .size = 16, .color = c.theme.muted });
    }
    ui.text(c, title, .{ .size = 13.5, .weight = .medium });
    if (detail.len > 0) ui.text(c, detail, .{ .size = 12, .color = c.theme.muted });
}

/// The last row of a list: "+ Add …". True when clicked.
pub fn addRow(c: *Context, label: []const u8, first: bool) bool {
    const th = c.theme;
    const x = theme.extraOf(c);
    if (!first) rule(c);
    ui.key(c, label);
    const r = ui.div(c).row().wFull().h(44).px(16).gap(10).itemsCenter().hover(x.row_hover).control();
    defer r.end();
    const fg = if (r.hovered()) th.text else th.muted;
    ui.icon(c, "plus", .{ .size = 13, .color = fg });
    ui.text(c, label, .{ .size = 13, .color = fg });
    c.addA11y(r.index, .button, label, "", false, true);
    return r.clicked();
}

/// A field with its name over it, as a form's.
pub fn labeled(c: *Context, label: []const u8, buffer: *ui.TextBuffer, placeholder: []const u8, password: bool) ui.TextFieldResult {
    ui.key(c, label);
    const col = ui.div(c).column().wFull().gap(6);
    defer col.end();
    ui.text(c, label, .{ .size = 12, .weight = .medium, .color = c.theme.muted });
    return field(c, buffer, placeholder, password);
}

/// A dialog over the page, whose buttons the caller draws with `actions`.
pub fn dialog(c: *Context, id: []const u8, open: *bool, title: []const u8, description: []const u8, width: f32) ?kit.Dialog {
    return kit.dialog(c, id, open, .{ .title = title, .description = description, .width = width, .ok = "", .cancel = "" });
}

/// Why the form above could not be saved (the app's banner, which the
/// dialog's dimming would otherwise hide).
pub fn formError(c: *Context, app: anytype) void {
    if (app.banner.items.len == 0) return;
    const th = c.theme;
    ui.key(c, "form-error");
    const r = ui.div(c).row().wFull().px(10).py(8).gap(8).itemsCenter().rounded(8).bg(th.danger.alpha(0.08)).border(th.danger.alpha(0.3));
    defer r.end();
    anim.nudge(c, r);
    ui.icon(c, "exclamationmark.triangle", .{ .size = 12, .color = th.danger });
    const t = ui.div(c).column().grow().minW(0);
    defer t.end();
    ui.text(c, app.banner.items, .{ .size = 12.5, .wrap = true });
}

pub const Choice = enum { none, cancel, ok };

/// Cancel and the main action at the foot of a dialog.
pub fn actions(c: *Context, ok: []const u8) Choice {
    const r = ui.div(c).row().wFull().gap(8).justifyEnd().pt(6);
    defer r.end();
    var out: Choice = .none;
    if (button(c, "Cancel", .ghost)) out = .cancel;
    if (button(c, ok, .primary)) out = .ok;
    return out;
}

/// A scrolling settings page with its content centred in a readable column.
pub const Page = struct {
    scroll: ui.Div,
    column: ui.Div,

    pub fn begin(c: *Context, id: []const u8) Page {
        return beginWidth(c, id, 720);
    }

    /// A page whose column is wider, for a dashboard.
    pub fn beginWidth(c: *Context, id: []const u8, max: f32) Page {
        ui.key(c, id);
        // The bar runs down the window's edge, outside the column.
        const scroll = ui.div(c).column().sizeFull().itemsCenter().scrollY().px(if (c.size.w < narrow) 16 else 32);
        ui.key(c, "column");
        const column = ui.div(c).column().wFull().maxW(max).gap(8).pt(8).pb(48);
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
