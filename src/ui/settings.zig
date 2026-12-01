//! Settings.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const config = @import("../core/config.zig");
const App = @import("../app.zig").App;
const speech_catalog = @import("../speech/catalog.zig");
const download = @import("../speech/download.zig");
const record = @import("../speech/record.zig");
const online = @import("../speech/online.zig");
const secrets = @import("../core/secrets.zig");

pub const version = "0.1.0";

pub fn view(c: *ui.Context, app: *App) void {
    const th = c.theme;
    const page = widgets.Page.begin(c, "settings");
    defer page.end();
    widgets.heading(c, "Settings", "Everything stays on this computer, except what you send to the providers you connect.");
    var v = app.cfg.value;
    var changed = false;

    widgets.section(c, "APPEARANCE");
    var look: usize = @intFromEnum(v.appearance);
    if (ui.segmented(c, &.{ "System", "Light", "Dark" }, &look)) {
        v.appearance = @enumFromInt(look);
        changed = true;
    }

    widgets.section(c, "ROTATION");
    var strategy: usize = @intFromEnum(v.strategy);
    if (ui.segmented(c, &.{ "In order", "Round robin" }, &strategy)) {
        v.strategy = @enumFromInt(strategy);
        changed = true;
    }
    ui.text(c, if (v.strategy == .priority) "The first healthy provider in your order answers; the next takes over when it fails or runs out." else "Each request starts with the next provider, spreading use across free tiers.", .{ .size = 12, .color = th.muted, .wrap = true });

    widgets.section(c, "SYSTEM TRAY");
    if (widgets.toggleRow(c, "Show Clover in the menu bar or system tray", "Click it for a compact chat. Closing the window keeps Clover there. Takes effect at the next start.", &v.tray)) changed = true;

    voice(c, app, &v, &changed);

    widgets.section(c, "DATA");
    ui.text(c, app.root.path, .{ .size = 12, .family = theme.mono, .color = th.muted, .wrap = true });
    {
        const row = ui.div(c).row().gap(8);
        defer row.end();
        if (widgets.iconTextButton(c, "folder", "Open data folder", .secondary)) _ = nanoui.shell.openPath(app.root.path);
    }
    ui.text(c, "Chats are plain JSON lines there. API keys and tokens are not: they are only in the system credential store.", .{ .size = 12, .color = th.muted, .wrap = true });

    widgets.section(c, "ABOUT");
    ui.text(c, "CLOVER " ++ version, .{ .size = 14, .family = theme.pixel });
    ui.text(c, "Native Zig, drawn with nanoui. Geist fonts by Vercel (OFL). Interface after T3 Code (MIT).", .{ .size = 12, .color = th.muted, .wrap = true });

    if (changed) app.cfg.commit(v) catch |e| app.failed("Could not save", e);
}

/// Voice input: off until a model is downloaded and chosen.
fn voice(c: *ui.Context, app: *App, v: *config.Config, changed: *bool) void {
    const th = c.theme;
    widgets.section(c, "VOICE INPUT");
    if (!record.supported) {
        ui.text(c, "Not available on this system yet.", .{ .size = 12, .color = th.muted });
        return;
    }
    ui.text(c, "Off by default, and nothing for it ships with Clover. Choose one way to speak your prompts. The recording is deleted once it has been read.", .{ .size = 12, .color = th.muted, .wrap = true });
    systemCard(c, v, changed);
    onlineCard(c, app, v, changed);
    ui.text(c, "Or download a model that runs on this computer. It leaves memory after 30 minutes unused.", .{ .size = 12, .color = th.muted, .wrap = true });
    if (speech_catalog.engine == null) return;
    const speech = &app.speech;
    for (&speech_catalog.models, 0..) |*m, i| {
        ui.keyInt(c, i);
        const card = widgets.card(c);
        defer card.end();
        const row = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer row.end();
        const active = std.mem.eql(u8, v.speech_model, m.id);
        const getting = speech.getting == m;
        const ready = speech.ready(m);
        {
            const body = ui.div(c).column().grow().minW(0).gap(2);
            defer body.end();
            ui.text(c, m.title, .{ .size = 13, .weight = .medium });
            ui.text(c, m.detail, .{ .size = 12, .color = th.muted, .wrap = true });
            const mb = @as(f64, @floatFromInt(speech.downloadSize(m))) / 1e6;
            if (getting and speech.download_thread != null) {
                const done = @as(f64, @floatFromInt(speech.progress.done.load(.acquire)));
                const total = @as(f64, @floatFromInt(@max(speech.total, 1)));
                ui.text(c, c.print("Downloading: {d:.0}% of {d:.0} MB", .{ 100 * done / total, total / 1e6 }), .{ .size = 12, .family = theme.mono, .color = th.accent });
                c.frameIn(0.5);
            } else if (getting and speech.download_error != null) {
                ui.text(c, download.explain(speech.download_error.?), .{ .size = 12, .color = th.danger, .wrap = true });
            } else ui.text(c, if (ready) (if (active) "In use" else "Downloaded") else c.print("{d:.0} MB to download", .{mb}), .{ .size = 12, .family = theme.mono, .color = th.muted });
        }
        if (getting and speech.download_thread != null) {
            if (widgets.button(c, "Pause", .secondary)) speech.pause();
        } else if (!ready) {
            const resume_ = getting and speech.download_error != null;
            if (speech.download_thread == null and widgets.button(c, if (resume_) "Resume" else "Download", .primary)) speech.get(m) catch |e| app.failed("Could not start the download", e);
        } else {
            if (widgets.button(c, if (active) "Turn off" else "Use", if (active) .secondary else .primary)) {
                v.speech_model = if (active) "" else m.id;
                changed.* = true;
            }
            if (widgets.button(c, "Remove", .danger)) {
                if (active) {
                    v.speech_model = "";
                    changed.* = true;
                }
                speech.remove(m);
            }
        }
    }
}

fn systemCard(c: *ui.Context, v: *config.Config, changed: *bool) void {
    const th = c.theme;
    ui.key(c, "voice-system");
    const card = widgets.card(c);
    defer card.end();
    const row = ui.div(c).row().wFull().gap(8).itemsCenter();
    defer row.end();
    const active = std.mem.eql(u8, v.speech_model, "system");
    {
        const body = ui.div(c).column().grow().minW(0).gap(2);
        defer body.end();
        ui.text(c, "This Mac's speech recognition", .{ .size = 13, .weight = .medium });
        ui.text(c, "Nothing to download. Uses your system language, offline where macOS can; otherwise the recording goes to Apple, and Clover says so.", .{ .size = 12, .color = th.muted, .wrap = true });
        if (active) ui.text(c, "In use", .{ .size = 12, .family = theme.mono, .color = th.muted });
    }
    if (widgets.button(c, if (active) "Turn off" else "Use", if (active) .secondary else .primary)) {
        v.speech_model = if (active) "" else "system";
        changed.* = true;
    }
}

fn onlineCard(c: *ui.Context, app: *App, v: *config.Config, changed: *bool) void {
    const th = c.theme;
    ui.key(c, "voice-online");
    if (!app.speech_fields_filled) {
        app.speech_fields_filled = true;
        app.speech_url_field.set(app.cfg.value.speech_url);
        app.speech_model_field.set(app.cfg.value.speech_online_model);
    }
    const card = widgets.card(c);
    defer card.end();
    const active = std.mem.eql(u8, v.speech_model, "online");
    ui.text(c, "Online service, with your API key", .{ .size = 13, .weight = .medium });
    ui.text(c, "Any OpenAI-style transcription service. Your recording is sent to it (it stays here only if the address is on this computer). The key is kept in the system credential store.", .{ .size = 12, .color = th.muted, .wrap = true });
    {
        const row = ui.div(c).row().gap(6);
        defer row.end();
        for (online.presets, 0..) |p, i| {
            ui.keyInt(c, i);
            if (widgets.button(c, p.name, .secondary)) {
                app.speech_url_field.set(p.url);
                app.speech_model_field.set(p.model);
            }
        }
    }
    _ = widgets.field(c, &app.speech_url_field, "Address, such as https://api.groq.com/openai/v1", false);
    _ = widgets.field(c, &app.speech_model_field, "Model", false);
    _ = widgets.field(c, &app.speech_key_field, "API key (leave empty to keep the saved one)", true);
    const row = ui.div(c).row().wFull().gap(8).justifyEnd().itemsCenter();
    defer row.end();
    if (active) {
        ui.text(c, "In use", .{ .size = 12, .family = theme.mono, .color = th.muted });
        if (widgets.button(c, "Turn off", .secondary)) {
            v.speech_model = "";
            changed.* = true;
        }
    }
    if (widgets.button(c, if (active) "Save" else "Save and use", .primary)) {
        const url = std.mem.trim(u8, app.speech_url_field.text(), " \t\r\n");
        const model = std.mem.trim(u8, app.speech_model_field.text(), " \t\r\n");
        var buf: [300]u8 = undefined;
        const account = online.account(&buf, url);
        if (account == null or model.len == 0) return app.setBanner("Enter the service's https address and a model name.");
        const key = std.mem.trim(u8, app.speech_key_field.text(), " \t\r\n");
        if (key.len > 0) {
            secrets.set(app.gpa, account.?, key) catch |e| return app.setBanner(secrets.explain(e));
            app.speech_key_field.clear();
        }
        // The fields' text is copied by the commit below.
        v.speech_url = c.print("{s}", .{url});
        v.speech_online_model = c.print("{s}", .{model});
        v.speech_model = "online";
        changed.* = true;
    }
}
