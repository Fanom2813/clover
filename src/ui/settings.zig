//! Settings: General, Voice input and About, in T3 Code's form: titled
//! sections, each a card of rows with the control at the right.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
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
    widgets.intro(c, "Everything stays on this computer, except what you send to the providers you connect.");
    var v = app.cfg.value;
    var changed = false;
    widgets.section(c, "Appearance");
    {
        const g = widgets.group(c);
        defer g.end();
        const r = widgets.settingRow(c, "Theme", "Follow the system, or keep Clover light or dark.", true);
        defer r.end();
        var look: ?usize = @backingInt(v.appearance);
        if (kit.select(c, "theme", &.{ "System", "Light", "Dark" }, &look, .{ .width = 130 })) {
            v.appearance = @fromBackingInt(@intCast(look.?));
            changed = true;
        }
    }
    widgets.section(c, "Providers");
    {
        const g = widgets.group(c);
        defer g.end();
        const r = widgets.settingRow(c, "Rotation", if (v.strategy == .priority) "The first healthy provider in your order answers; the next takes over when it fails or runs out." else "Each request starts with the next provider, spreading use across free tiers.", true);
        defer r.end();
        var strategy: ?usize = @backingInt(v.strategy);
        if (kit.select(c, "rotation", &.{ "In order", "Round robin" }, &strategy, .{ .width = 130 })) {
            v.strategy = @fromBackingInt(@intCast(strategy.?));
            changed = true;
        }
    }
    widgets.section(c, "Menu bar");
    {
        const g = widgets.group(c);
        defer g.end();
        const r = widgets.settingRow(c, "Show Clover in the menu bar", "Click it for a compact chat. Closing the window keeps Clover there. Takes effect at the next start.", true);
        defer r.end();
        if (ui.toggle(c, "", &v.tray)) changed = true;
    }
    widgets.section(c, "Data");
    {
        const g = widgets.group(c);
        defer g.end();
        const r = widgets.row(c, "Data folder", .{ .detail = app.root.path, .mono = true, .first = true });
        defer r.end();
        if (widgets.iconTextButton(c, "folder", "Open", .secondary)) _ = nanoui.shell.openPath(app.root.path);
    }
    {
        const note = ui.div(c).wFull().px(4).pt(8);
        defer note.end();
        ui.text(c, "Chats are plain JSON lines there. API keys and tokens never are: they live only in the system credential store.", .{ .size = 12, .color = th.muted, .wrap = true });
    }
    if (changed) app.cfg.commit(v) catch |e| app.failed("Could not save", e);
}

/// What Clover is, and what it is made of.
pub fn about(c: *ui.Context, app: *App) void {
    _ = app;
    const th = c.theme;
    const x = theme.extraOf(c);
    const page = widgets.Page.begin(c, "about");
    defer page.end();
    {
        const g = widgets.group(c);
        defer g.end();
        const hero = ui.div(c).row().wFull().p(16).gap(14).itemsCenter();
        defer hero.end();
        {
            const mark = ui.div(c).size(48, 48).center().rounded(12).bg(x.row_hover).border(th.border);
            defer mark.end();
            ui.icon(c, "sparkle", .{ .size = 22, .color = th.text });
        }
        const words = ui.div(c).column().grow().minW(0).gap(4);
        defer words.end();
        ui.text(c, "CLOVER", .{ .size = 17, .family = theme.pixel, .tracking = 0.6 });
        ui.text(c, "Version " ++ version ++ " · many providers, one quiet window", .{ .size = 12, .color = th.muted, .wrap = true });
    }
    widgets.section(c, "Built with");
    {
        const g = widgets.group(c);
        defer g.end();
        const parts = [_]struct { name: []const u8, detail: []const u8 }{
            .{ .name = "Zig and nanoui", .detail = "Native windows and controls, drawn with Metal. No browser engine." },
            .{ .name = "Geist", .detail = "Sans, Mono, Serif and Pixel, by Vercel (SIL Open Font License)." },
            .{ .name = "md4c and RaTeX", .detail = "Markdown, and typeset math." },
            .{ .name = "T3 Code", .detail = "The interface follows its design (MIT)." },
        };
        for (parts, 0..) |p, i| widgets.settingRow(c, p.name, p.detail, i == 0).end();
    }
    widgets.section(c, "Privacy");
    {
        const g = widgets.group(c);
        defer g.end();
        widgets.settingRow(c, "Local first", "Chats and settings stay on this computer. Prompts go only to the providers you connect; keys live in the system credential store.", true).end();
        widgets.row(c, "Third-party notices", .{ .detail = "THIRD_PARTY_NOTICES.md, beside the app's source", .mono = true }).end();
    }
}

/// The Voice input screen.
pub fn voicePage(c: *ui.Context, app: *App) void {
    const th = c.theme;
    const page = widgets.Page.begin(c, "voice");
    defer page.end();
    widgets.intro(c, "Off by default, and nothing for it ships with Clover. Choose one way to speak your prompts; the recording is deleted once it has been read.");
    if (!record.supported) {
        const g = widgets.group(c);
        defer g.end();
        widgets.empty(c, "waveform.path.ecg", "Not available on this system yet", "");
        return;
    }
    var v = app.cfg.value;
    var changed = false;
    widgets.section(c, "On this Mac");
    {
        const g = widgets.group(c);
        defer g.end();
        const active = std.mem.eql(u8, v.speech_model, "system");
        const r = widgets.settingRow(c, "Speech recognition", "Nothing to download. Uses your system language, offline where macOS can; otherwise the recording goes to Apple, and Clover says so.", true);
        defer r.end();
        if (useButton(c, active)) {
            v.speech_model = if (active) "" else "system";
            changed = true;
        }
    }
    widgets.section(c, "Online service");
    onlineGroup(c, app, &v, &changed);
    if (speech_catalog.engine != null) {
        widgets.section(c, "Downloaded models");
        models(c, app, &v, &changed);
        const note = ui.div(c).wFull().px(4).pt(8);
        defer note.end();
        ui.text(c, "Models run on this computer and leave memory after 30 minutes unused.", .{ .size = 12, .color = th.muted, .wrap = true });
    }
    if (changed) app.cfg.commit(v) catch |e| app.failed("Could not save", e);
}

/// "Use" for what is off, "Turn off" for what is in use.
fn useButton(c: *ui.Context, active: bool) bool {
    return widgets.button(c, if (active) "Turn off" else "Use", if (active) .secondary else .primary);
}

fn models(c: *ui.Context, app: *App, v: *config.Config, changed: *bool) void {
    const th = c.theme;
    const speech = &app.speech;
    const g = widgets.group(c);
    defer g.end();
    for (&speech_catalog.models, 0..) |*m, i| {
        ui.keyInt(c, i);
        const active = std.mem.eql(u8, v.speech_model, m.id);
        const getting = speech.getting == m;
        const ready = speech.ready(m);
        const mb = @as(f64, @floatFromInt(speech.downloadSize(m))) / 1e6;
        const state: []const u8 = if (getting and speech.download_thread != null) blk: {
            const done = @as(f64, @floatFromInt(speech.progress.done.load(.acquire)));
            const total = @as(f64, @floatFromInt(@max(speech.total, 1)));
            c.frameIn(0.5);
            break :blk c.print("Downloading: {d:.0}% of {d:.0} MB", .{ 100 * done / total, total / 1e6 });
        } else if (ready) (if (active) "In use" else "Downloaded") else c.print("{d:.0} MB to download", .{mb});
        const r = widgets.row(c, m.title, .{ .detail = m.detail, .status = state, .status_color = if (getting and speech.download_thread != null) th.accent else null, .first = i == 0 });
        defer r.end();
        if (getting and speech.download_error != null and speech.download_thread == null)
            ui.text(c, download.explain(speech.download_error.?), .{ .size = 12, .color = th.danger, .wrap = true });
        const buttons = ui.div(c).row().gap(8).itemsCenter();
        defer buttons.end();
        if (getting and speech.download_thread != null) {
            if (widgets.button(c, "Pause", .secondary)) speech.pause();
        } else if (!ready) {
            const resume_ = getting and speech.download_error != null;
            if (speech.download_thread == null and widgets.button(c, if (resume_) "Resume" else "Download", .secondary)) speech.get(m) catch |e| app.failed("Could not start the download", e);
        } else {
            if (widgets.iconButton(c, "trash", "Remove the model", false)) {
                if (active) {
                    v.speech_model = "";
                    changed.* = true;
                }
                speech.remove(m);
            }
            if (useButton(c, active)) {
                v.speech_model = if (active) "" else m.id;
                changed.* = true;
            }
        }
    }
}

fn onlineGroup(c: *ui.Context, app: *App, v: *config.Config, changed: *bool) void {
    ui.key(c, "voice-online");
    if (!app.speech_fields_filled) {
        app.speech_fields_filled = true;
        app.speech_url_field.set(app.cfg.value.speech_url);
        app.speech_model_field.set(app.cfg.value.speech_online_model);
    }
    const g = widgets.group(c);
    defer g.end();
    const active = std.mem.eql(u8, v.speech_model, "online");
    widgets.settingRow(c, "With your API key", "Any OpenAI-style transcription service. Your recording is sent to it (it stays here only if the address is on this computer). The key is kept in the system credential store.", true).end();
    widgets.rule(c);
    const form = ui.div(c).column().wFull().px(16).py(14).gap(12);
    defer form.end();
    _ = widgets.labeled(c, "Address", &app.speech_url_field, "https://api.groq.com/openai/v1", false);
    _ = widgets.labeled(c, "Model", &app.speech_model_field, "whisper-large-v3-turbo", false);
    _ = widgets.labeled(c, "API key", &app.speech_key_field, "Leave empty to keep the saved one", true);
    const row = ui.div(c).row().wFull().gap(8).justifyEnd().itemsCenter();
    defer row.end();
    if (active and widgets.button(c, "Turn off", .ghost)) {
        v.speech_model = "";
        changed.* = true;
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
