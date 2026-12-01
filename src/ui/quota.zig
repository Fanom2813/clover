//! A free tier's figures: what sources state, beside what Clover itself has
//! sent. Neither is the provider's own count, and the screen says so.
const std = @import("std");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const catalog = @import("../catalog/catalog.zig");
const usage = @import("../core/usage.zig");

const Window = struct { field: []const u8, label: []const u8 };
const windows = [_]Window{
    .{ .field = "rpm", .label = "requests / minute" },
    .{ .field = "rph", .label = "requests / hour" },
    .{ .field = "rpd", .label = "requests / day" },
    .{ .field = "rpmo", .label = "requests / month" },
    .{ .field = "tpm", .label = "tokens / minute" },
    .{ .field = "tph", .label = "tokens / hour" },
    .{ .field = "tpd", .label = "tokens / day" },
    .{ .field = "tpmo", .label = "tokens / month" },
};

/// "30 req/min · 1k req/day · 200k tok/day", or "" if nothing is stated.
pub fn summary(c: *ui.Context, l: catalog.Limits) []const u8 {
    const short = [_][]const u8{ "req/min", "req/h", "req/day", "req/mo", "tok/min", "tok/h", "tok/day", "tok/mo" };
    var out: std.ArrayList(u8) = .empty;
    inline for (windows, short) |w, unit| {
        const n = @field(l, w.field);
        if (n > 0) out.print(c.alloc(), "{s}{s} {s}", .{ if (out.items.len > 0) " · " else "", widgets.short(c, n), unit }) catch {};
    }
    return out.items;
}

/// A bar for each stated window: what was sent, of what is allowed.
pub fn meters(c: *ui.Context, title: []const u8, l: catalog.Limits, used: usage.Counted) void {
    if (!l.any()) return;
    const th = c.theme;
    ui.key(c, title);
    const col = ui.div(c).column().wFull().gap(4);
    defer col.end();
    ui.text(c, title, .{ .size = 12, .family = theme.mono, .truncate = .middle });
    inline for (windows) |w| {
        const limit = @field(l, w.field);
        if (limit > 0) {
            const sent = @field(used, w.field);
            ui.key(c, w.field);
            const row = ui.div(c).row().wFull().gap(10).itemsCenter();
            defer row.end();
            {
                const name = ui.div(c).column().w(130);
                defer name.end();
                ui.text(c, w.label, .{ .size = 12, .color = th.muted });
            }
            ui.progress(c, @floatCast(std.math.clamp(@as(f64, @floatFromInt(sent)) / @as(f64, @floatFromInt(limit)), 0, 1)), .{ .px = 200 });
            ui.text(c, c.print("{s} of {s}", .{ widgets.short(c, sent), widgets.short(c, limit) }), .{ .size = 12, .family = theme.mono, .color = if (sent >= limit) th.danger else th.text });
        }
    }
}

/// The share of a subscription window an agent says is used.
pub fn planMeter(c: *ui.Context, label: []const u8, used: i16, reset: i64, now: i64) void {
    // A window that has reset since it was reported says nothing now.
    if (used < 0 or (reset > 0 and reset <= now)) return;
    const th = c.theme;
    ui.key(c, label);
    const row = ui.div(c).row().wFull().gap(10).itemsCenter();
    defer row.end();
    {
        const name = ui.div(c).column().w(130);
        defer name.end();
        ui.text(c, label, .{ .size = 12, .color = th.muted });
    }
    ui.progress(c, @as(f32, @floatFromInt(used)) / 100, .{ .px = 200 });
    ui.text(c, c.print("{d}% used", .{used}), .{ .size = 12, .family = theme.mono });
    if (reset > now) ui.text(c, if (reset - now < 60) "resets within a minute" else c.print("resets in {s}", .{widgets.ago(c, now, reset)}), .{ .size = 11, .family = theme.mono, .color = theme.extraOf(c).faint });
}
