//! The composer: the prompt, the model and agent pickers, send and stop.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const anim = @import("anim.zig");
const registry = @import("../core/registry.zig");
const App = @import("../app.zig").App;

pub fn view(c: *ui.Context, app: *App, compact: bool) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    ui.key(c, "composer");
    const box = ui.div(c).column().wFull().rounded(if (compact) 14 else 20).bg(x.composer).border(th.border).px(if (compact) 12 else 16).pt(12).pb(8).gap(8).shadow(.{ .color = .{ .a = if (th.dark) 0.4 else 0.05 }, .blur = 24, .y = 8 });
    defer box.end();
    const result = ui.textArea(c, &app.composer, .{
        .placeholder = "Ask anything. /skill-name loads a skill",
        .size = 14,
        .min_lines = if (compact) 1 else 2,
        .max_lines = 10,
    });
    if (result.submitted) app.send();

    const row = ui.div(c).row().wFull().gap(4).itemsCenter();
    defer row.end();
    if (!compact) agentPicker(c, app);
    ui.spacer(c);
    modelPicker(c, app);
    const busy = app.engine.busy();
    const ready = busy or std.mem.trim(u8, app.composer.text(), " \n\t").len > 0;
    const send = ui.div(c).size(30, 30).center().roundedFull().control().bg(if (ready) th.accent else th.track);
    defer send.end();
    anim.lift(c, send, ready);
    ui.icon(c, if (busy) "stop.circle" else "arrow.up", .{ .size = 14, .color = if (ready) th.accent_text else th.muted });
    c.addA11y(send.index, .button, if (busy) "Stop" else "Send", "", false, ready);
    if (send.clicked() and ready) {
        if (busy) app.stop() else app.send();
    }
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
