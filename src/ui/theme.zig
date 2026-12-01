//! Clover's look: T3 Code's palette and sizes (its `index.css`), set in the
//! Geist family. Sans for the interface, Mono for anything technical, Serif
//! for headings, Pixel for the few decorative marks.
const std = @import("std");
const ui = @import("nanoui").ui;
const Color = ui.Color;

pub const sans = "Geist";
pub const mono = "Geist Mono";
pub const serif = "Geist Serif";
pub const pixel = "Geist Pixel";

const font_files = [_][]const u8{
    @embedFile("font-sans"),
    @embedFile("font-sans-medium"),
    @embedFile("font-sans-semibold"),
    @embedFile("font-mono"),
    @embedFile("font-mono-medium"),
    @embedFile("font-serif"),
    @embedFile("font-pixel"),
};

var registered = false;

pub fn registerFonts() void {
    if (registered) return;
    registered = true;
    for (font_files) |f| if (!ui.registerFont(f)) std.log.warn("a bundled font could not be registered", .{});
}

/// Colors nanoui's theme has no name for.
pub const Extra = struct {
    sidebar: Color,
    row_hover: Color,
    row_active: Color,
    message: Color,
    composer: Color,
    code: Color,
    warning: Color,
    faint: Color,
};

pub const dark: ui.Theme = .{
    .dark = true,
    .background = .hex(0x000000),
    .surface = .hex(0x111111),
    .surface_hover = .hex(0x1c1c1c),
    .text = .hex(0xf5f5f5),
    .muted = .hex(0xa1a1a1),
    .border = .{ .r = 1, .g = 1, .b = 1, .a = 0.08 },
    .accent = .hex(0x356df3),
    .accent_hover = .hex(0x4a7ef5),
    .accent_text = .white,
    .track = .hex(0x262626),
    .knob = .hex(0xf5f5f5),
    .danger = .hex(0xf87171),
    .success = .hex(0x34d399),
    .shadow = .{ .a = 0.5 },
    .font = sans,
    .mono_font = mono,
};

pub const light: ui.Theme = .{
    .dark = false,
    .background = .hex(0xfcfcfc),
    .surface = .hex(0xffffff),
    .surface_hover = .hex(0xf4f4f5),
    .text = .hex(0x18181b),
    .muted = .hex(0x71717a),
    .border = .hex(0xe4e4e7),
    .accent = .hex(0x1d4ed8),
    .accent_hover = .hex(0x2559e0),
    .accent_text = .white,
    .track = .hex(0xe4e4e7),
    .knob = .white,
    .danger = .hex(0xdc2626),
    .success = .hex(0x059669),
    .shadow = .{ .a = 0.1 },
    .font = sans,
    .mono_font = mono,
};

pub fn extra(th: ui.Theme) Extra {
    return if (th.dark) .{
        .sidebar = .hex(0x0c0c0c),
        .row_hover = .{ .r = 1, .g = 1, .b = 1, .a = 0.045 },
        .row_active = .{ .r = 1, .g = 1, .b = 1, .a = 0.08 },
        .message = .hex(0x1a1a1a),
        .composer = .hex(0x0e0e0e),
        .code = .hex(0x101010),
        .warning = .hex(0xfbbf24),
        .faint = .hex(0x6b6b6b),
    } else .{
        .sidebar = .hex(0xfafafa),
        .row_hover = .{ .a = 0.035 },
        .row_active = .{ .a = 0.065 },
        .message = .hex(0xececee),
        .composer = .white,
        .code = .hex(0xf6f6f7),
        .warning = .hex(0xb45309),
        .faint = .hex(0xa1a1aa),
    };
}

pub fn extraOf(c: *const ui.Context) Extra {
    return extra(c.theme);
}
