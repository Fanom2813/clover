//! The conversation: T3 Code's header, timeline and composer.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const anim = @import("anim.zig");
const markdown = @import("markdown.zig");
const composer = @import("composer.zig");
const commands = @import("commands.zig");
const history = @import("../core/history.zig");
const app_mod = @import("../app.zig");
const util = @import("../core/util.zig");
const App = app_mod.App;

pub const column_width = 736;

const Disclosure = struct { open: bool = false };
/// What an answer's height was measured for.
const Measured = struct { width: f32 = 0, len: usize = 0 };

pub fn view(c: *ui.Context, app: *App) void {
    const col = ui.div(c).column().sizeFull();
    defer col.end();
    if (app.conv == null) return empty(c, app);
    timeline(c, app, false);
    bottom(c, app, false);
}

/// T3 Code's draft hero: a serif question over the composer.
fn empty(c: *ui.Context, app: *App) void {
    const th = c.theme;
    const d = ui.div(c).column().sizeFull().center().px(20).gap(18);
    defer d.end();
    ui.text(c, "What should we work on?", .{ .size = 32, .family = theme.serif });
    const n = app.connectedCount();
    if (n == 0) {
        const hint = ui.div(c).column().itemsCenter().gap(10);
        defer hint.end();
        ui.text(c, "Connect a provider to start. Many have free tiers, and some need no key.", .{ .size = 13, .color = th.muted, .wrap = true });
        if (widgets.iconTextButton(c, "network", "Browse providers", .primary)) app.view = .providers;
    }
    const wrap = ui.div(c).column().wFull().maxW(column_width).gap(8);
    defer wrap.end();
    commands.view(c, app);
    notices(c, app);
    composer.view(c, app, false);
}

pub fn timeline(c: *ui.Context, app: *App, compact: bool) void {
    const conv = &app.conv.?;
    ui.key(c, conv.id);
    const scroll = ui.div(c).column().wFull().grow().itemsCenter().scrollY().px(if (compact) 12 else 20);
    defer scroll.end();
    c.node(scroll.index).style.follow_end = true;
    c.node(scroll.index).style.selectable = true;
    ui.key(c, "lane");
    const lane = ui.div(c).column().wFull().maxW(column_width).gap(if (compact) 10 else 16).pt(16).pb(24);
    defer lane.end();

    const messages = conv.messages.items;
    // A long chat draws its latest part; the rest on request.
    const first = messages.len -| app.shown;
    if (first > 0) {
        const more = ui.div(c).row().wFull().justifyCenter();
        defer more.end();
        if (widgets.button(c, c.print("Show {d} earlier messages", .{@min(first, app_mod.shown_step)}), .ghost)) app.shown += app_mod.shown_step;
    }
    for (messages[first..], first..) |m, i| {
        ui.keyInt(c, i);
        message(c, app, m, i + 1 == messages.len);
    }
    if (app.liveHere()) streaming(c, app);
    // With the banner dismissed, or after a restart, the way back is here.
    if (app.banner.items.len == 0 and app.unanswered()) {
        ui.key(c, "retry");
        const row = ui.div(c).row().wFull().justifyEnd();
        defer row.end();
        if (widgets.iconTextButton(c, "arrow.clockwise", "Retry", .ghost)) app.retry();
    }
}

fn message(c: *ui.Context, app: *App, m: history.Message, last: bool) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    switch (m.role) {
        .user => {
            const row = ui.div(c).row().wFull().justifyEnd();
            defer row.end();
            // The one just sent arrives; the rest are simply there.
            if (last) anim.enter(c, row, 10);
            const bubble = ui.div(c).column().maxW(column_width * 0.8).px(16).py(10).rounded(18).bg(x.message);
            defer bubble.end();
            if (m.content.len > 0) ui.text(c, m.content, .{ .size = 14, .wrap = true, .line_height = 21 });
            for (m.files, 0..) |f, j| {
                ui.keyInt(c, j);
                const chip = ui.div(c).row().gap(6).itemsCenter().pt(4);
                defer chip.end();
                ui.icon(c, if (f.mime.len > 0) "photo" else "doc", .{ .size = 12, .color = th.muted });
                ui.text(c, f.name, .{ .size = 12, .family = theme.mono, .color = th.muted });
            }
        },
        .tool => toolRow(c, m),
        .assistant => {
            const col = ui.div(c).column().wFull().gap(8);
            defer col.end();
            if (m.reasoning.len > 0) reasoning(c, m.reasoning);
            if (m.content.len > 0) answer(c, m.content);
            for (m.calls, 0..) |call, j| {
                ui.keyInt(c, j);
                const row = ui.div(c).row().wFull().gap(8).itemsCenter();
                defer row.end();
                ui.icon(c, "terminal", .{ .size = 12, .color = th.muted });
                ui.text(c, call.name, .{ .size = 12, .family = theme.mono, .color = th.muted });
                const rest = ui.div(c).column().grow().minW(0);
                defer rest.end();
                ui.text(c, util.clip(call.arguments, 200), .{ .size = 12, .family = theme.mono, .color = x.faint, .truncate = .ellipsis });
            }
            if (m.content.len == 0 and m.calls.len > 0) return;
            const foot = ui.div(c).row().wFull().gap(8).itemsCenter();
            defer foot.end();
            if (m.content.len > 0 and widgets.iconButton(c, "doc.on.doc", "Copy answer", false)) markdown.toClipboard(c, m.content);
            if (last and !app.engine.busy() and widgets.iconButton(c, "arrow.clockwise", "Answer again", false)) app.regenerate();
            const meta = ui.div(c).column().grow().minW(0);
            defer meta.end();
            ui.text(c, c.print("{s} · {s} · {s}{d} in / {s}{d} out", .{ m.provider, m.model, if (m.estimated) "~" else "", m.tokens_in, if (m.estimated) "~" else "", m.tokens_out }), .{ .size = 11, .family = theme.mono, .color = x.faint, .truncate = .ellipsis });
        },
    }
}

/// An answer's text. Layout costs with every box, seen or not, so one well
/// out of view keeps only the room it took when last drawn. Not while text is
/// selected: copying needs every line of the selection.
fn answer(c: *ui.Context, content: []const u8) void {
    const d = ui.div(c).column().wFull();
    defer d.end();
    const seen = c.state(Measured, "measured");
    if (c.rects.get(d.id())) |r| {
        const margin = c.size.h;
        const far = r.y + r.h < -margin or r.y > c.size.h + margin;
        if (far and r.h > 0 and r.w == seen.width and content.len == seen.len and c.selection.anchor == null) {
            ui.div(c).h(r.h).end();
            return;
        }
        // The width it is being drawn at; its height follows in this frame.
        seen.* = .{ .width = r.w, .len = content.len };
    }
    markdown.view(c, content);
}

fn toolRow(c: *ui.Context, m: history.Message) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const open = &c.state(Disclosure, "tool-open").open;
    const box = ui.div(c).column().wFull().rounded(8).border(th.border);
    defer box.end();
    {
        const head = ui.div(c).row().wFull().px(10).py(7).gap(8).itemsCenter().hover(x.row_hover).control();
        defer head.end();
        anim.chevron(c, open.*, 10, th.muted);
        ui.text(c, c.print("Result of {s}", .{m.name}), .{ .size = 12, .weight = .medium, .color = th.muted });
        if (head.clicked()) {
            open.* = !open.*;
            c.changed = true;
        }
    }
    const folded = anim.fold(c, "result", open.*) orelse return;
    defer folded.end();
    const body = ui.div(c).column().wFull().px(10).pb(8).maxH(260).scrollY();
    defer body.end();
    ui.text(c, util.clip(m.content, 8000), .{ .size = 12, .family = theme.mono, .mono = true, .wrap = true });
}

fn reasoning(c: *ui.Context, text: []const u8) void {
    const th = c.theme;
    const open = &c.state(Disclosure, "reasoning-open").open;
    const col = ui.div(c).column().wFull().gap(6);
    defer col.end();
    {
        const head = ui.div(c).row().gap(6).itemsCenter().control();
        defer head.end();
        ui.text(c, "Reasoning", .{ .size = 12, .color = th.muted });
        anim.chevron(c, open.*, 10, th.muted);
        if (head.clicked()) {
            open.* = !open.*;
            c.changed = true;
        }
    }
    const folded = anim.fold(c, "thought", open.*) orelse return;
    defer folded.end();
    ui.text(c, util.clip(text, 20_000), .{ .size = 12.5, .color = th.muted, .wrap = true });
}

fn streaming(c: *ui.Context, app: *App) void {
    const th = c.theme;
    ui.key(c, "streaming");
    const col = ui.div(c).column().wFull().gap(8);
    defer col.end();
    anim.enter(c, col, 8);
    const s = &app.stream;
    if (s.reasoning.items.len > 0) reasoning(c, s.reasoning.items);
    if (s.content.items.len > 0) markdown.view(c, s.content.items);
    const row = ui.div(c).row().gap(8).itemsCenter();
    defer row.end();
    {
        // Breathes while an answer is on the way, in steps as T3 Code's
        // does: six redraws a second, not one every frame.
        const dot = ui.div(c);
        defer dot.end();
        if (!c.reduce_motion) {
            const step = @floor(c.time * 6);
            _ = dot.opacity(0.7 + 0.3 * @as(f32, @floatCast(@cos(step * std.math.pi / 6.0))));
            c.frameIn(1.0 / 6.0);
        }
        ui.icon(c, "circle.dotted", .{ .size = 12, .color = th.accent });
    }
    ui.text(c, if (s.provider.items.len == 0) "Choosing a provider…" else c.print("{s} · {s}", .{ s.provider.items, s.model.items }), .{ .size = 11, .family = theme.mono, .color = th.muted });
}

/// The notices, approval and composer pinned under the timeline.
pub fn bottom(c: *ui.Context, app: *App, compact: bool) void {
    const d = ui.div(c).column().wFull().itemsCenter().px(if (compact) 10 else 20).pb(if (compact) 10 else 16);
    defer d.end();
    const lane = ui.div(c).column().wFull().maxW(column_width).gap(8);
    defer lane.end();
    commands.view(c, app);
    notices(c, app);
    composer.view(c, app, compact);
}

fn notices(c: *ui.Context, app: *App) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    if (app.approval) |p| {
        ui.key(c, "approval");
        const box = ui.div(c).column().wFull().p(12).gap(8).rounded(12).bg(th.surface).border(x.warning.alpha(0.5));
        defer box.end();
        anim.enter(c, box, 10);
        ui.text(c, "APPROVAL NEEDED", .{ .size = 11, .weight = .semibold, .color = x.warning, .tracking = 0.6 });
        ui.text(c, p.title, .{ .size = 13, .weight = .medium, .wrap = true });
        {
            const args = ui.div(c).column().wFull().maxH(140).scrollY();
            defer args.end();
            ui.text(c, util.clip(p.detail, 4000), .{ .size = 12, .family = theme.mono, .mono = true, .color = th.muted, .wrap = true });
        }
        const row = ui.div(c).row().gap(8).wFull().justifyEnd();
        defer row.end();
        if (widgets.button(c, "Decline", .danger)) app.decide(.deny);
        if (widgets.button(c, "Allow for session", .secondary)) app.decide(.always);
        if (widgets.button(c, "Allow once", .primary)) app.decide(.once);
    }
    if (app.engine.busy() and app.stream.notice.items.len > 0) {
        ui.key(c, "notice");
        ui.text(c, app.stream.notice.items, .{ .size = 12, .color = x.warning, .wrap = true });
    }
    if (app.banner.items.len > 0) {
        ui.key(c, "banner");
        const box = ui.div(c).row().wFull().px(12).py(8).gap(8).rounded(10).bg(th.danger.alpha(0.1)).border(th.danger.alpha(0.35)).itemsCenter();
        defer box.end();
        anim.enter(c, box, 10);
        ui.icon(c, "exclamationmark.triangle", .{ .size = 13, .color = th.danger });
        {
            const body = ui.div(c).column().grow().minW(0);
            defer body.end();
            ui.text(c, app.banner.items, .{ .size = 12.5, .wrap = true });
        }
        if (app.unanswered() and widgets.button(c, "Retry", .secondary)) app.retry();
        if (widgets.iconButton(c, "xmark", "Dismiss", false)) app.banner.clearRetainingCapacity();
    }
}
