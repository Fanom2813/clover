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
const tools = @import("chat_tools.zig");
const history = @import("../core/history.zig");
const app_mod = @import("../app.zig");
const util = @import("../core/util.zig");
const App = app_mod.App;

pub const column_width = 736;

const Disclosure = struct { open: bool = false };
/// What an answer's height was measured for.
const Measured = struct { width: f32 = 0, len: usize = 0 };
/// When the answer was last copied, for the check mark that says so.
const Copied = struct { at: f64 = -10 };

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
    const narrow = c.size.w < widgets.narrow;
    const d = ui.div(c).column().sizeFull().center().px(if (narrow) 12 else 20).gap(20);
    defer d.end();
    {
        ui.key(c, "hero");
        const hero = ui.div(c).column().itemsCenter().gap(8);
        defer hero.end();
        anim.enter(c, hero, 8);
        ui.text(c, "What should we work on?", .{ .size = if (narrow) 24 else 32, .family = theme.serif });
        const n = app.connectedCount();
        if (n == 0) {
            const hint = ui.div(c).column().itemsCenter().gap(12).pt(4);
            defer hint.end();
            ui.text(c, "Connect a provider to start. Many have free tiers, and some need no key.", .{ .size = 13, .color = th.muted, .wrap = true });
            if (widgets.iconTextButton(c, "network", "Browse providers", .primary)) app.view = .providers;
        }
    }
    const wrap = ui.div(c).column().wFull().maxW(column_width).gap(8);
    defer wrap.end();
    commands.view(c, app);
    notices(c, app);
    composer.view(c, app, false);
}

pub fn timeline(c: *ui.Context, app: *App, compact: bool) void {
    const conv = &app.conv.?;
    const narrow = compact or c.size.w < widgets.narrow;
    ui.key(c, conv.id);
    // A frame for the floating "to the end" button over the timeline.
    const frame = ui.div(c).column().wFull().grow();
    defer frame.end();
    ui.key(c, "scroll");
    const scroll = ui.div(c).column().wFull().grow().itemsCenter().scrollY().px(if (narrow) 12 else 20);
    c.node(scroll.index).style.follow_end = true;
    c.node(scroll.index).style.selectable = true;
    {
        defer scroll.end();
        ui.key(c, "lane");
        const lane = ui.div(c).column().wFull().maxW(column_width).gap(if (compact) 12 else 18).pt(16).pb(24);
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
            // Tool results are drawn under the call they answer.
            if (m.role == .tool) continue;
            ui.keyInt(c, i);
            message(c, app, messages, i);
        }
        if (app.liveHere()) streaming(c, app);
        // With the banner dismissed, or after a restart, the way back is here.
        if (app.banner.items.len == 0 and app.unanswered()) {
            ui.key(c, "retry");
            const row = ui.div(c).row().wFull();
            defer row.end();
            if (widgets.iconTextButton(c, "arrow.clockwise", "Retry", .secondary)) app.retry();
        }
    }
    toEnd(c, frame, scroll);
}

/// A round button over the foot of the timeline while it is scrolled up,
/// which takes it back to the newest message.
fn toEnd(c: *ui.Context, frame: ui.Div, scroll: ui.Div) void {
    const th = c.theme;
    const id = scroll.id();
    const left = ui.scrollMax(c, id) - (c.scroll.get(id) orelse 0);
    const show = left > 80;
    const t = ui.tween(c, id, 0x544f45, if (show) 1 else 0, 0.18, .ease_out);
    if (t <= 0.001) return;
    const r = c.rects.get(frame.id()) orelse return;
    ui.key(c, "to-end");
    const size = 32;
    const b = ui.div(c).absolute().offset(r.w / 2 - size / 2, r.h - size - 12 + (1 - t) * 8).size(size, size).center().roundedFull().bg(th.surface).border(th.border).hover(th.surface_hover).control().opacity(t).shadow(.{ .color = .{ .a = if (th.dark) 0.5 else 0.12 }, .blur = 12, .y = 4 });
    defer b.end();
    anim.press(c, b);
    {
        // An arrow up, turned to point down.
        const a = ui.div(c).size(16, 16).center().rotate(std.math.pi);
        defer a.end();
        ui.icon(c, "arrow.up", .{ .size = 14, .color = th.text });
    }
    c.addA11y(b.index, .button, "Scroll to the newest message", "", false, true);
    if (b.clicked() and show) {
        ui.scrollToEnd(c, id);
        c.changed = true;
    }
}

fn message(c: *ui.Context, app: *App, messages: []const history.Message, i: usize) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const m = messages[i];
    const last = i + 1 == messages.len;
    switch (m.role) {
        .user => {
            const row = ui.div(c).row().wFull().justifyEnd();
            defer row.end();
            // The one just sent arrives; the rest are simply there.
            if (last or (i + 2 == messages.len and app.liveHere())) anim.enter(c, row, 10);
            const bubble = ui.div(c).column().maxW(column_width * 0.8).px(16).py(10).gap(6).rounded(18).bg(x.message);
            defer bubble.end();
            if (m.content.len > 0) ui.text(c, m.content, .{ .size = 14, .wrap = true, .line_height = 21 });
            for (m.files, 0..) |f, j| {
                ui.keyInt(c, j);
                const chip = ui.div(c).row().gap(6).itemsCenter().px(8).py(4).rounded(8).bg(th.background.alpha(0.35));
                defer chip.end();
                ui.icon(c, if (f.mime.len > 0) "photo" else "doc", .{ .size = 12, .color = th.muted });
                ui.text(c, f.name, .{ .size = 12, .family = theme.mono, .color = th.muted });
            }
        },
        .tool => {},
        .assistant => {
            const col = ui.div(c).column().wFull().gap(10);
            defer col.end();
            if (m.reasoning.len > 0) reasoning(c, m.reasoning, false);
            if (m.steps.len > 0) tools.steps(c, m.steps, false);
            if (m.content.len > 0) answer(c, m.content);
            if (m.calls.len > 0) tools.calls(c, app, messages, i);
            if (m.content.len == 0) return;
            actions(c, app, m, col, last and !app.liveHere());
        },
    }
}

/// Copy, answer again, and where the answer came from: shown under the
/// newest answer, and under the others while the pointer is on them.
fn actions(c: *ui.Context, app: *App, m: history.Message, col: ui.Div, newest: bool) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    ui.key(c, "actions");
    const foot = ui.div(c).row().wFull().gap(2).itemsCenter();
    defer foot.end();
    const shown = anim.reveal(c, foot, newest or col.hovered() or foot.hovered());
    if (shown <= 0.01) {
        // Keeps its room, so nothing moves as it appears.
        ui.div(c).h(28).end();
        return;
    }
    const copied = c.state(Copied, "copied");
    const since = c.time - copied.at;
    const fresh = since < 1.6;
    // Not while a turn runs: its tick redraws, and a timed frame would hold
    // back the spinner meanwhile.
    if (fresh and !app.engine.busy()) c.frameIn(@floatCast(1.6 - since));
    if (widgets.iconButton(c, if (fresh) "checkmark" else "doc.on.doc", if (fresh) "Copied" else "Copy answer", false)) {
        markdown.toClipboard(c, m.content);
        copied.at = c.time;
    }
    if (newest and !app.engine.busy() and widgets.iconButton(c, "arrow.clockwise", "Answer again", false)) app.regenerate();
    const meta = ui.div(c).column().grow().minW(0).pl(6);
    defer meta.end();
    const est = if (m.estimated) "~" else "";
    ui.text(c, c.print("{s} · {s} · {s}{d} in / {s}{d} out", .{ m.provider, m.model, est, m.tokens_in, est, m.tokens_out }), .{ .size = 11, .family = theme.mono, .color = if (shown > 0) x.faint else th.muted, .truncate = .ellipsis });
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

/// The model's reasoning, folded. While it is still thinking, its latest
/// line shows under the heading, and the heading breathes.
fn reasoning(c: *ui.Context, text: []const u8, live: bool) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const open = &c.state(Disclosure, "reasoning-open").open;
    const col = ui.div(c).column().wFull().gap(6);
    defer col.end();
    {
        const head = ui.div(c).row().gap(6).itemsCenter().control().py(2);
        defer head.end();
        ui.icon(c, "brain", .{ .size = 12, .color = th.muted });
        {
            const label = ui.div(c);
            defer label.end();
            if (live) anim.breathe(c, label, 1.8, 0.45, 0);
            ui.text(c, if (live) "Thinking" else "Reasoning", .{ .size = 12.5, .weight = .medium, .color = if (head.hovered()) th.text else th.muted });
        }
        anim.chevron(c, open.*, 10, th.muted);
        c.addA11y(head.index, .button, if (open.*) "Hide reasoning" else "Show reasoning", "", open.*, true);
        if (head.clicked()) {
            open.* = !open.*;
            c.changed = true;
        }
    }
    if (live and !open.*) {
        const tail = std.mem.trim(u8, text, " \n\t");
        const nl = std.mem.lastIndexOfScalar(u8, tail, '\n');
        const line = if (nl) |n| tail[n + 1 ..] else tail;
        const d = ui.div(c).wFull().pl(18);
        defer d.end();
        ui.text(c, util.clip(line, 300), .{ .size = 12, .color = x.faint, .truncate = .ellipsis });
    }
    const folded = anim.fold(c, "thought", open.*) orelse return;
    defer folded.end();
    // A rule down the left, as a quotation.
    const body = ui.div(c).row().wFull().gap(12).pl(5);
    defer body.end();
    ui.div(c).w(2).hFull().rounded(1).bg(th.border).end();
    const words = ui.div(c).column().grow().minW(0);
    defer words.end();
    ui.text(c, util.clip(text, 20_000), .{ .size = 12.5, .color = th.muted, .wrap = true, .line_height = 19 });
}

fn streaming(c: *ui.Context, app: *App) void {
    ui.key(c, "streaming");
    const col = ui.div(c).column().wFull().gap(10);
    defer col.end();
    anim.enter(c, col, 8);
    const s = &app.stream;
    if (s.reasoning.items.len > 0) reasoning(c, s.reasoning.items, s.content.items.len == 0 and s.steps.items.len == 0);
    if (s.steps.items.len > 0) tools.steps(c, s.steps.items, true);
    if (s.content.items.len > 0) markdown.view(c, s.content.items);
    working(c, app);
}

/// T3 Code's "Working for 12s": a turning ring, a breathing label, the time
/// so far, and who is answering. The ring and the breath are drawn by the
/// GPU; the view is built again once a second, for the time.
fn working(c: *ui.Context, app: *App) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const s = &app.stream;
    ui.key(c, "working");
    const row = ui.div(c).row().wFull().h(22).gap(8).itemsCenter();
    defer row.end();
    anim.spinner(c, 12, th.muted);
    const label: []const u8 = if (s.provider.items.len == 0) "Choosing a provider" else if (s.content.items.len > 0) "Writing" else if (s.reasoning.items.len > 0) "Thinking" else "Working";
    {
        const d = ui.div(c);
        defer d.end();
        anim.breathe(c, d, 1.8, 0.5, 0);
        ui.text(c, label, .{ .size = 12.5, .weight = .medium, .color = th.muted });
    }
    if (s.started_ms > 0) {
        const ms = util.nowMs(app.io) - s.started_ms;
        const secs = @divTrunc(@max(ms, 0), 1000);
        const text = if (secs < 60) c.print("{d}s", .{secs}) else c.print("{d}m {d}s", .{ @divTrunc(secs, 60), @mod(secs, 60) });
        ui.text(c, text, .{ .size = 11.5, .family = theme.mono, .color = x.faint });
        // One frame at the next whole second, as nanoui means `frameIn` for
        // ("a clock's second"); the spinner and the breathing label are
        // the GPU's and cost no layout meanwhile (see `docs/nanoui-pacing.patch`).
        c.frameIn(@as(f32, @floatFromInt(1000 - @mod(@max(ms, 0), 1000))) / 1000.0);
    }
    if (s.provider.items.len > 0) {
        const who = ui.div(c).column().grow().minW(0);
        defer who.end();
        ui.text(c, c.print("{s} · {s}", .{ s.provider.items, s.model.items }), .{ .size = 11, .family = theme.mono, .color = x.faint, .truncate = .ellipsis });
    }
}

/// The notices, approval and composer pinned under the timeline.
pub fn bottom(c: *ui.Context, app: *App, compact: bool) void {
    const narrow = compact or c.size.w < widgets.narrow;
    const d = ui.div(c).column().wFull().itemsCenter().px(if (narrow) 10 else 20).pb(if (compact) 10 else 14);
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
        const box = ui.div(c).column().wFull().p(14).gap(10).rounded(14).bg(th.surface).border(x.warning.alpha(0.45)).shadow(.{ .color = .{ .a = if (th.dark) 0.4 else 0.06 }, .blur = 18, .y = 6 });
        defer box.end();
        anim.enter(c, box, 10);
        {
            const head = ui.div(c).row().gap(8).itemsCenter();
            defer head.end();
            ui.icon(c, "hand.raised", .{ .size = 13, .color = x.warning });
            ui.text(c, "Approval needed", .{ .size = 12, .weight = .semibold, .color = x.warning });
        }
        ui.text(c, p.title, .{ .size = 13.5, .weight = .medium, .wrap = true });
        {
            // The block scrolls by itself, its bar along its own edge.
            const args = ui.div(c).column().wFull().maxH(160).scrollY().px(10).py(8).rounded(8).bg(x.code);
            defer args.end();
            ui.text(c, util.clip(p.detail, 4000), .{ .size = 12, .family = theme.mono, .mono = true, .color = th.muted, .wrap = true });
        }
        const row = ui.div(c).row().gap(8).wFull().justifyEnd();
        defer row.end();
        if (widgets.button(c, "Decline", .ghost)) app.decide(.deny);
        if (widgets.button(c, "Allow for session", .secondary)) app.decide(.always);
        if (widgets.button(c, "Allow once", .primary)) app.decide(.once);
    }
    if (app.engine.busy() and app.stream.notice.items.len > 0) {
        ui.key(c, "notice");
        const row = ui.div(c).row().wFull().gap(8).itemsCenter().px(4);
        defer row.end();
        anim.enter(c, row, 4);
        ui.icon(c, "info.circle", .{ .size = 12, .color = x.warning });
        const body = ui.div(c).column().grow().minW(0);
        defer body.end();
        ui.text(c, app.stream.notice.items, .{ .size = 12, .color = x.warning, .wrap = true });
    }
    if (app.banner.items.len > 0) {
        ui.key(c, "banner");
        const box = ui.div(c).row().wFull().pl(12).pr(6).py(8).gap(10).rounded(12).bg(th.danger.alpha(if (th.dark) 0.08 else 0.06)).border(th.danger.alpha(0.3)).itemsCenter();
        defer box.end();
        anim.enter(c, box, 10);
        anim.nudge(c, box);
        ui.icon(c, "exclamationmark.triangle", .{ .size = 13, .color = th.danger });
        {
            const body = ui.div(c).column().grow().minW(0);
            defer body.end();
            ui.text(c, app.banner.items, .{ .size = 12.5, .wrap = true, .line_height = 18 });
        }
        if (app.unanswered() and widgets.iconTextButton(c, "arrow.clockwise", "Retry", .secondary)) app.retry();
        if (widgets.iconButton(c, "xmark", "Dismiss", false)) app.banner.clearRetainingCapacity();
    }
}
