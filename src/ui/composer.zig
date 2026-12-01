//! The composer: the prompt, the model and agent pickers, send and stop.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const anim = @import("anim.zig");
const config = @import("../core/config.zig");
const registry = @import("../core/registry.zig");
const usage = @import("../core/usage.zig");
const util = @import("../core/util.zig");
const attachments = @import("../core/attach.zig");
const speech_catalog = @import("../speech/catalog.zig");
const record = @import("../speech/record.zig");
const system_speech = @import("../speech/system.zig");
const Source = @import("../speech/speech.zig").Source;
const App = @import("../app.zig").App;

/// What the composer remembers between frames, apart from its text.
const Memory = struct {
    /// Where ↑ has gone back to among this chat's prompts.
    recalled: ?u32 = null,
    /// The `/` menu's highlighted row, and whether Esc put the menu away.
    selected: u32 = 0,
    dismissed: bool = false,
};

pub fn view(c: *ui.Context, app: *App, compact: bool) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    ui.key(c, "composer");
    const box = ui.div(c).column().wFull().rounded(if (compact) 14 else 20).bg(x.composer).border(th.border).px(if (compact) 12 else 16).pt(12).pb(8).gap(8).shadow(.{ .color = .{ .a = if (th.dark) 0.4 else 0.05 }, .blur = 24, .y = 8 });
    defer box.end();
    // Files dropped anywhere on the composer are attached.
    c.acceptDrop(box.index);
    if (c.dropAt(box.index)) |dropped| for (dropped.urls) |url| {
        if (attachments.pathFromUrl(c.alloc(), url)) |path| app.attachFile(path);
    };
    if (app.attached.items.len > 0) attachedRow(c, app);
    const memory = c.state(Memory, "memory");
    const offered = slashMatches(c, app);
    if (offered == null) memory.dismissed = false;
    if (offered) |list| if (!memory.dismissed) slashMenu(c, app, memory, list);
    recall(c, app, memory);
    const result = ui.textArea(c, &app.composer, .{
        .placeholder = "Ask anything. Type / for skills",
        .size = 14,
        .min_lines = if (compact) 1 else 2,
        .max_lines = 10,
    });
    if (result.submitted) {
        memory.recalled = null;
        app.send();
    }
    if (app.queued.items.len > 0 and app.liveHere()) queuedRow(c, app);

    // Where the model may work, and how freely. On their own row: the one
    // below is full at the narrowest window.
    if (!compact) {
        const where = ui.div(c).row().wFull().gap(4).itemsCenter();
        defer where.end();
        folderPicker(c, app);
        if (app.cfg.value.folder.len > 0) modePicker(c, app);
    }
    const row = ui.div(c).row().wFull().gap(4).itemsCenter();
    defer row.end();
    // The file panel would close the tray's popover, so only the window has it.
    if (!compact and widgets.iconButton(c, "paperclip", "Attach files", false)) pickFiles(c, app);
    if (!compact) {
        agentPicker(c, app);
        effortPicker(c, app);
        meter(c, app);
    } else ui.spacer(c);
    modelPicker(c, app);
    microphone(c, app);
    const typed = std.mem.trim(u8, app.composer.text(), " \n\t").len > 0 or app.attached.items.len > 0;
    // While answering: stop, unless there is something to queue behind it.
    const busy = app.engine.busy() and !(typed and app.liveHere());
    const ready = busy or typed;
    const send = ui.div(c).size(30, 30).center().roundedFull().control().bg(if (ready) th.accent else th.track);
    defer send.end();
    anim.lift(c, send, ready);
    ui.icon(c, if (busy) "stop.circle" else "arrow.up", .{ .size = 14, .color = if (ready) th.accent_text else th.muted });
    c.addA11y(send.index, .button, if (busy) "Stop" else if (app.engine.busy()) "Queue" else "Send", "", false, ready);
    if (send.clicked() and ready) {
        if (busy) app.stop() else app.send();
    }
}

/// What voice input is set to use, if that can be used.
fn speechSource(app: *App) ?Source {
    const cfg = app.cfg.value;
    if (std.mem.eql(u8, cfg.speech_model, "system")) return if (system_speech.supported) .system else null;
    if (std.mem.eql(u8, cfg.speech_model, "online")) {
        if (!record.supported or cfg.speech_url.len == 0 or cfg.speech_online_model.len == 0) return null;
        return .{ .online = .{ .url = cfg.speech_url, .model = cfg.speech_online_model } };
    }
    const model = speech_catalog.find(cfg.speech_model) orelse return null;
    return if (app.speech.ready(model)) .{ .local = model } else null;
}

/// Shown only once voice input is turned on in Settings.
fn microphone(c: *ui.Context, app: *App) void {
    const source = speechSource(app) orelse return;
    ui.key(c, "microphone");
    if (app.speech.busy()) {
        // So that an answer which never comes is noticed.
        c.frameIn(1);
        ui.text(c, "Transcribing…", .{ .size = 11, .family = theme.mono, .color = c.theme.muted });
        return;
    }
    if (app.speech.recorder) |r| {
        // The time limit ends it too; look again shortly.
        c.frameIn(0.25);
        ui.text(c, "Listening…", .{ .size = 11, .family = theme.mono, .color = c.theme.danger });
        if (widgets.iconButton(c, "stop.circle", "Stop and transcribe", true) or !r.recording()) {
            app.speech.stopRecording(source) catch |e| switch (e) {
                error.Unsupported, error.NotBundled, error.Denied, error.Asked, error.Unavailable => |x| app.setBanner(system_speech.explain(x)),
                else => app.failed("Could not transcribe", e),
            };
            if (app.speech.listening and app.speech.left_computer) app.setBanner("This Mac cannot recognise your language offline, so the recording went to Apple.");
            c.changed = true;
        }
    } else if (widgets.iconButton(c, "mic", "Speak (up to 30 s)", false)) {
        // Permission is asked before anything is recorded, not after.
        if (source == .system) system_speech.authorize() catch |e| return app.setBanner(system_speech.explain(e));
        app.speech.startRecording() catch |e| app.setBanner(record.explain(e));
        c.changed = true;
    }
}

fn pickFiles(c: *ui.Context, app: *App) void {
    const paths = (nanoui.dialog.open(app.gpa, .{ .title = "Attach files", .button = "Attach", .multiple = true }) catch return) orelse return;
    defer nanoui.dialog.freePaths(app.gpa, paths);
    for (paths) |path| app.attachFile(path);
    c.changed = true;
}

fn attachedRow(c: *ui.Context, app: *App) void {
    const th = c.theme;
    ui.key(c, "attached");
    const col = ui.div(c).column().wFull().gap(2);
    defer col.end();
    var remove: ?usize = null;
    for (app.attached.items, 0..) |f, i| {
        ui.keyInt(c, i);
        const row = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer row.end();
        anim.enter(c, row, 6);
        ui.icon(c, if (f.mime.len > 0) "photo" else "doc", .{ .size = 12, .color = th.muted });
        {
            const name = ui.div(c).column().grow().minW(0);
            defer name.end();
            ui.text(c, f.name, .{ .size = 12, .family = theme.mono, .truncate = .ellipsis });
        }
        if (widgets.iconButton(c, "xmark", "Remove file", false)) remove = i;
    }
    if (remove) |i| app.detach(i);
}

/// Takes a key from the text area: a key press, or the editing command
/// macOS sends for it.
fn take(c: *ui.Context, key: @TypeOf(c.input.key.?), command: anytype) bool {
    if (c.input.key) |k| if (k == key) {
        c.input.key = null;
        c.changed = true;
        return true;
    };
    for (c.input.ops, 0..) |op, i| {
        if (op != .command or op.command != command) continue;
        const rest = c.alloc().alloc(@TypeOf(op), c.input.ops.len - 1) catch return false;
        @memcpy(rest[0..i], c.input.ops[0..i]);
        @memcpy(rest[i..], c.input.ops[i + 1 ..]);
        c.input.ops = rest;
        c.changed = true;
        return true;
    }
    return false;
}

/// ↑ in an empty composer brings back this chat's earlier prompts, ↓ goes
/// forward again. Once edited, the arrows are the caret's.
fn recall(c: *ui.Context, app: *App, memory: *Memory) void {
    const conv = if (app.conv) |*v| v else return;
    var prompts: std.ArrayList([]const u8) = .empty;
    for (conv.messages.items) |m| if (m.role == .user) prompts.append(c.alloc(), m.content) catch return;
    const at: ?u32 = if (memory.recalled) |i| (if (i < prompts.items.len and std.mem.eql(u8, prompts.items[i], app.composer.text())) i else null) else null;
    memory.recalled = at;
    if (prompts.items.len == 0 or (at == null and app.composer.text().len > 0)) return;
    if (take(c, .up, .move_up)) {
        const i: u32 = if (at) |v| v -| 1 else @intCast(prompts.items.len - 1);
        memory.recalled = i;
        app.composer.set(prompts.items[i]);
    } else if (at) |v| if (take(c, .down, .move_down)) {
        const next = v + 1;
        memory.recalled = if (next < prompts.items.len) next else null;
        app.composer.set(if (next < prompts.items.len) prompts.items[next] else "");
    };
}

const max_offered = 6;

/// The skills a `/word` being typed could mean; null when none is.
fn slashMatches(c: *ui.Context, app: *App) ?[]const []const u8 {
    const text = app.composer.text();
    if (text.len == 0 or text[0] != '/' or std.mem.indexOfAny(u8, text, " \n") != null) return null;
    var out: std.ArrayList([]const u8) = .empty;
    for (app.skills) |s| {
        if (out.items.len == max_offered) break;
        if (app.skillEnabled(s.name) and widgets.contains(s.name, text[1..])) out.append(c.alloc(), s.name) catch break;
    }
    return out.items;
}

fn slashMenu(c: *ui.Context, app: *App, memory: *Memory, list: []const []const u8) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    ui.key(c, "slash");
    const menu = ui.div(c).column().wFull().gap(1);
    defer menu.end();
    anim.enter(c, menu, 6);
    if (list.len == 0) {
        ui.text(c, "No skill by that name. Add skills on the Skills screen.", .{ .size = 12, .color = th.muted });
        if (take(c, .escape, .cancel)) memory.dismissed = true;
        return;
    }
    const n: u32 = @intCast(list.len);
    memory.selected = @min(memory.selected, n - 1);
    if (take(c, .up, .move_up)) memory.selected = (memory.selected + n - 1) % n;
    if (take(c, .down, .move_down)) memory.selected = (memory.selected + 1) % n;
    if (take(c, .escape, .cancel)) memory.dismissed = true;
    var chosen: ?[]const u8 = null;
    if (take(c, .enter, .insert_newline) or take(c, .tab, .insert_tab)) chosen = list[memory.selected];
    for (list, 0..) |name, i| {
        ui.keyInt(c, i);
        const row = ui.div(c).row().wFull().px(8).py(5).gap(8).itemsCenter().rounded(6).hover(x.row_hover).control();
        defer row.end();
        if (i == memory.selected) _ = row.bg(x.row_active);
        ui.icon(c, "sparkles", .{ .size = 11, .color = th.muted });
        ui.text(c, c.print("/{s}", .{name}), .{ .size = 12.5, .family = theme.mono });
        if (row.clicked()) chosen = name;
    }
    if (chosen) |name| {
        app.composer.set(c.print("/{s} ", .{name}));
        app.composer.focus();
        memory.selected = 0;
    }
}

/// The prompt waiting for the answer to end.
fn queuedRow(c: *ui.Context, app: *App) void {
    const th = c.theme;
    ui.key(c, "queued");
    const row = ui.div(c).row().wFull().gap(8).itemsCenter();
    defer row.end();
    anim.enter(c, row, 6);
    ui.text(c, "QUEUED", .{ .size = 10, .weight = .semibold, .color = th.muted, .tracking = 0.6 });
    {
        const body = ui.div(c).column().grow().minW(0);
        defer body.end();
        ui.text(c, app.queued.items, .{ .size = 12, .color = th.muted, .truncate = .ellipsis });
    }
    if (widgets.iconButton(c, "xmark", "Edit instead", false)) app.unqueue();
}

fn pickerButton(c: *ui.Context, icon: []const u8, label: []const u8, open: *bool) ui.Div {
    const th = c.theme;
    const d = ui.div(c).row().h(28).px(8).gap(6).itemsCenter().rounded(8).hover(theme.extraOf(c).row_hover).control();
    ui.icon(c, icon, .{ .size = 12, .color = th.muted });
    ui.text(c, label, .{ .size = 13, .weight = .medium, .color = th.muted });
    ui.icon(c, "chevron.down", .{ .size = 9, .color = th.muted });
    if (d.clicked()) {
        open.* = !open.*;
        c.changed = true;
    }
    return d;
}

fn option(c: *ui.Context, label: []const u8, detail: []const u8, selected: bool) bool {
    const th = c.theme;
    const d = ui.div(c).row().wFull().px(8).py(6).gap(8).itemsCenter().rounded(6).hover(theme.extraOf(c).row_active).control();
    defer d.end();
    {
        const col = ui.div(c).column().grow().minW(0).gap(1);
        defer col.end();
        ui.text(c, label, .{ .size = 13, .truncate = .ellipsis });
        if (detail.len > 0) ui.text(c, detail, .{ .size = 11, .family = theme.mono, .color = th.muted, .truncate = .ellipsis });
    }
    if (selected) ui.icon(c, "checkmark", .{ .size = 11, .color = th.accent });
    return d.clicked();
}

const Picker = struct { open: bool = false };

fn modelPicker(c: *ui.Context, app: *App) void {
    const state = c.state(Picker, "model-picker");
    const cfg = app.cfg.value;
    const label = if (cfg.pin_provider.len == 0) "Auto rotate" else if (cfg.pin_model.len > 0) c.print("{s}", .{cfg.pin_model}) else if (registry.find(cfg, cfg.pin_provider)) |p| p.name else cfg.pin_provider;
    const trigger = pickerButton(c, "sparkle", label, &state.open);
    trigger.end();
    const anchor = c.rects.get(trigger.id());
    const panel = kit.popover(c, "models", &state.open, anchor, .{ .width = 340, .placement = .top_end }) orelse return;
    defer panel.end();
    const list = ui.div(c).column().wFull().maxH(360).scrollY().gap(1);
    defer list.end();
    if (option(c, "Auto rotate", "The first healthy provider answers", cfg.pin_provider.len == 0)) pin(c, app, &state.open, "", "");
    var any = false;
    for (cfg.providers, 0..) |s, i| {
        const p = registry.find(cfg, s.id) orelse continue;
        if (!app.connected(p)) continue;
        any = true;
        ui.keyInt(c, i);
        const group = ui.div(c).column().wFull();
        defer group.end();
        widgets.section(c, p.name);
        const models = registry.models(c.alloc(), app.root, p) catch continue;
        var shown: usize = 0;
        for (models, 0..) |m, j| {
            if (!registry.chats(m)) continue;
            ui.keyInt(c, j);
            const selected = std.mem.eql(u8, cfg.pin_provider, p.id) and std.mem.eql(u8, cfg.pin_model, m);
            if (option(c, m, "", selected)) return pin(c, app, &state.open, p.id, m);
            shown += 1;
            // A marketplace lists thousands; the provider screen searches them.
            if (shown == 25) break;
        }
    }
    if (!any) ui.text(c, "No provider is connected yet.", .{ .size = 12, .color = c.theme.muted });
}

const efforts = [_]struct { value: []const u8, label: []const u8, detail: []const u8 }{
    .{ .value = "", .label = "Default", .detail = "Whatever the model does by itself" },
    .{ .value = "low", .label = "Low", .detail = "Answers sooner" },
    .{ .value = "medium", .label = "Medium", .detail = "" },
    .{ .value = "high", .label = "High", .detail = "Thinks longer; uses more tokens" },
};

fn effortPicker(c: *ui.Context, app: *App) void {
    const state = c.state(Picker, "effort-picker");
    var label: []const u8 = "Effort";
    for (efforts[1..]) |e| if (std.mem.eql(u8, app.cfg.value.effort, e.value)) {
        label = e.label;
    };
    const trigger = pickerButton(c, "brain", label, &state.open);
    trigger.end();
    const anchor = c.rects.get(trigger.id());
    const panel = kit.popover(c, "effort", &state.open, anchor, .{ .width = 270, .placement = .top_start }) orelse return;
    defer panel.end();
    ui.text(c, "Reasoning models only. Others ignore or refuse it.", .{ .size = 11, .color = c.theme.muted, .wrap = true });
    for (efforts, 0..) |e, i| {
        ui.keyInt(c, i);
        if (!option(c, e.label, e.detail, std.mem.eql(u8, app.cfg.value.effort, e.value))) continue;
        var v = app.cfg.value;
        v.effort = e.value;
        app.cfg.commit(v) catch |x| app.failed("Could not save", x);
        state.open = false;
        c.changed = true;
    }
}

/// What this chat last cost in context, and what the provider that answered
/// says is left. Shows only figures that are known; "~" marks estimates.
fn meter(c: *ui.Context, app: *App) void {
    const d = ui.div(c).column().grow().minW(0).px(8);
    defer d.end();
    const conv = app.conv orelse return;
    var i = conv.messages.items.len;
    const m = while (i > 0) : (i -= 1) {
        if (conv.messages.items[i - 1].role == .assistant) break conv.messages.items[i - 1];
    } else return;
    const tokens = m.tokens_in + m.tokens_out;
    if (tokens == 0) return;
    var line = c.print("{s}{d} tokens in context", .{ if (m.estimated) "~" else "", tokens });
    for (app.cfg.value.providers) |s| {
        const p = registry.find(app.cfg.value, s.id) orelse continue;
        if (!std.mem.eql(u8, p.name, m.provider)) continue;
        const q = app.ledger.quota(p.id) orelse break;
        // A window that has since reset says nothing about now.
        if (q.requests_left >= 0 and (q.requests_reset == 0 or q.requests_reset > util.nowSec(app.io)))
            line = c.print("{s} · {d} requests left", .{ line, q.requests_left });
        break;
    }
    ui.text(c, line, .{ .size = 11, .family = theme.mono, .color = theme.extraOf(c).faint, .truncate = .ellipsis });
}

fn pin(c: *ui.Context, app: *App, open: *bool, provider: []const u8, model: []const u8) void {
    var v = app.cfg.value;
    v.pin_provider = provider;
    v.pin_model = model;
    app.cfg.commit(v) catch |e| app.failed("Could not save", e);
    open.* = false;
    c.changed = true;
}

fn agentPicker(c: *ui.Context, app: *App) void {
    const state = c.state(Picker, "agent-picker");
    const cfg = app.cfg.value;
    const trigger = pickerButton(c, "person.fill", if (cfg.agent.len == 0) "Chat" else cfg.agent, &state.open);
    trigger.end();
    const anchor = c.rects.get(trigger.id());
    const panel = kit.popover(c, "agents", &state.open, anchor, .{ .width = 260, .placement = .top_start }) orelse return;
    defer panel.end();
    var chosen: ?[]const u8 = null;
    if (option(c, "Chat", "No agent", cfg.agent.len == 0)) chosen = "";
    for (cfg.agents, 0..) |g, i| {
        ui.keyInt(c, i);
        if (option(c, g.name, g.model, std.mem.eql(u8, cfg.agent, g.name))) chosen = g.name;
    }
    if (option(c, "Manage agents…", "", false)) {
        app.view = .agents;
        state.open = false;
        c.changed = true;
    }
    if (chosen) |name| {
        var v = app.cfg.value;
        v.agent = name;
        app.cfg.commit(v) catch |e| app.failed("Could not save", e);
        state.open = false;
        c.changed = true;
    }
}

fn folderPicker(c: *ui.Context, app: *App) void {
    const state = c.state(Picker, "folder-picker");
    const folder = app.cfg.value.folder;
    const trigger = pickerButton(c, "folder", if (folder.len == 0) "No project folder" else std.fs.path.basename(folder), &state.open);
    trigger.end();
    const anchor = c.rects.get(trigger.id());
    const panel = kit.popover(c, "folders", &state.open, anchor, .{ .width = 320, .placement = .top_start }) orelse return;
    defer panel.end();
    ui.text(c, "With a folder open, the model can read and change files and run commands in it. Commands are not sandboxed.", .{ .size = 11, .color = c.theme.muted, .wrap = true });
    var chosen: ?[]const u8 = null;
    if (folder.len > 0 and option(c, "Close folder", folder, false)) chosen = "";
    if (option(c, "Open folder…", "", false)) {
        state.open = false;
        c.changed = true;
        const paths = (nanoui.dialog.open(app.gpa, .{ .title = "Open a project folder", .button = "Open", .files = false, .directories = true }) catch return) orelse return;
        defer nanoui.dialog.freePaths(app.gpa, paths);
        if (paths.len > 0) app.setFolder(paths[0]);
        return;
    }
    if (chosen) |path| {
        app.setFolder(path);
        state.open = false;
        c.changed = true;
    }
}

const modes = [_]struct { value: config.Mode, icon: []const u8, label: []const u8, detail: []const u8 }{
    .{ .value = .supervised, .icon = "lock", .label = "Supervised", .detail = "Ask before commands and file changes" },
    .{ .value = .accept_edits, .icon = "pencil", .label = "Auto-accept edits", .detail = "Edit in the folder; ask for the rest" },
    .{ .value = .full_access, .icon = "exclamationmark.triangle", .label = "Full access", .detail = "Run and edit anything without asking" },
};

fn modePicker(c: *ui.Context, app: *App) void {
    const state = c.state(Picker, "mode-picker");
    const current = modes[@backingInt(app.cfg.value.mode)];
    const trigger = pickerButton(c, current.icon, current.label, &state.open);
    trigger.end();
    const anchor = c.rects.get(trigger.id());
    const panel = kit.popover(c, "modes", &state.open, anchor, .{ .width = 300, .placement = .top_start }) orelse return;
    defer panel.end();
    for (modes, 0..) |m, i| {
        ui.keyInt(c, i);
        if (!option(c, m.label, m.detail, m.value == app.cfg.value.mode)) continue;
        var v = app.cfg.value;
        v.mode = m.value;
        app.cfg.commit(v) catch |x| app.failed("Could not save", x);
        state.open = false;
        c.changed = true;
    }
}
