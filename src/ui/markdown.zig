//! Answers drawn from Markdown: paragraphs, serif headings, lists, quotes,
//! tables and code blocks with a copy button. Inline styles are nanoui's.
const std = @import("std");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");

const size = 14;

pub const Block = union(enum) {
    paragraph: []const u8,
    heading: struct { level: u8, text: []const u8 },
    item: struct { indent: u8, marker: []const u8, text: []const u8 },
    quote: []const u8,
    code: struct { lang: []const u8, text: []const u8 },
    table: []const []const u8,
    rule,
};

pub const Blocks = struct {
    rest: []const u8,

    fn nextLine(b: *Blocks) ?[]const u8 {
        if (b.rest.len == 0) return null;
        const end = std.mem.indexOfScalar(u8, b.rest, '\n') orelse b.rest.len;
        const line = b.rest[0..end];
        b.rest = b.rest[@min(end + 1, b.rest.len)..];
        return std.mem.trimEnd(u8, line, "\r");
    }

    fn peek(b: *const Blocks) ?[]const u8 {
        var copy = b.*;
        return copy.nextLine();
    }

    /// The next block, its text a part of the source (tables and paragraphs
    /// joined in `a`).
    pub fn next(b: *Blocks, a: std.mem.Allocator) ?Block {
        while (b.nextLine()) |line| {
            const t = std.mem.trimStart(u8, line, " ");
            if (t.len == 0) continue;
            if (std.mem.startsWith(u8, t, "```")) {
                const lang = std.mem.trim(u8, t[3..], " `");
                const start = b.rest;
                var len: usize = 0;
                while (b.peek()) |l| {
                    if (std.mem.startsWith(u8, std.mem.trimStart(u8, l, " "), "```")) {
                        _ = b.nextLine();
                        break;
                    }
                    _ = b.nextLine();
                    len = start.len - b.rest.len;
                }
                return .{ .code = .{ .lang = lang, .text = std.mem.trimEnd(u8, start[0..len], "\r\n") } };
            }
            var level: u8 = 0;
            while (level < t.len and t[level] == '#') level += 1;
            if (level > 0 and level <= 6 and level < t.len and t[level] == ' ') return .{ .heading = .{ .level = level, .text = t[level + 1 ..] } };
            if (std.mem.eql(u8, t, "---") or std.mem.eql(u8, t, "***")) return .rule;
            const indent: u8 = @intCast(@min((line.len - t.len) / 2, 6));
            if (t.len >= 2 and (t[0] == '-' or t[0] == '*' or t[0] == '+') and t[1] == ' ') return .{ .item = .{ .indent = indent, .marker = "•", .text = t[2..] } };
            var digits: usize = 0;
            while (digits < t.len and std.ascii.isDigit(t[digits])) digits += 1;
            if (digits > 0 and digits < 4 and digits + 1 < t.len and t[digits] == '.' and t[digits + 1] == ' ') return .{ .item = .{ .indent = indent, .marker = t[0 .. digits + 1], .text = t[digits + 2 ..] } };
            if (t[0] == '>') return .{ .quote = std.mem.trimStart(u8, t[1..], " ") };
            if (t[0] == '|') {
                var rows: std.ArrayList([]const u8) = .empty;
                rows.append(a, t) catch return null;
                while (b.peek()) |l| {
                    const r = std.mem.trimStart(u8, l, " ");
                    if (r.len == 0 or r[0] != '|') break;
                    _ = b.nextLine();
                    // The |---|---| line only separates the header.
                    if (std.mem.indexOfNone(u8, r, "|-: ") != null) rows.append(a, r) catch break;
                }
                return .{ .table = rows.items };
            }
            var text: std.ArrayList(u8) = .empty;
            text.appendSlice(a, t) catch return null;
            while (b.peek()) |l| {
                const n = std.mem.trimStart(u8, l, " ");
                if (n.len == 0 or startsBlock(n)) break;
                _ = b.nextLine();
                text.print(a, "\n{s}", .{n}) catch break;
            }
            return .{ .paragraph = text.items };
        }
        return null;
    }
};

fn startsBlock(t: []const u8) bool {
    if (t[0] == '#' or t[0] == '>' or t[0] == '|') return true;
    if (std.mem.startsWith(u8, t, "```")) return true;
    if (t.len >= 2 and (t[0] == '-' or t[0] == '*' or t[0] == '+') and t[1] == ' ') return true;
    var d: usize = 0;
    while (d < t.len and std.ascii.isDigit(t[d])) d += 1;
    return d > 0 and d + 1 < t.len and t[d] == '.' and t[d + 1] == ' ';
}

fn inlineText(c: *ui.Context, src: []const u8, style: ui.TextStyle) void {
    var s = style;
    s.wrap = true;
    ui.markdown.view(c, src, s, .{ .code_background = theme.extraOf(c).row_active });
}

pub fn view(c: *ui.Context, source: []const u8) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const col = ui.div(c).column().wFull().gap(8);
    defer col.end();
    var blocks: Blocks = .{ .rest = source };
    var n: u64 = 0;
    while (blocks.next(c.alloc())) |block| : (n += 1) {
        ui.keyInt(c, n);
        switch (block) {
            .paragraph => |p| inlineText(c, p, .{ .size = size, .line_height = 22 }),
            .heading => |h| {
                const d = ui.div(c).wFull().pt(6);
                defer d.end();
                inlineText(c, h.text, .{ .size = if (h.level == 1) 22 else if (h.level == 2) 19 else 16, .family = theme.serif });
            },
            .item => |it| {
                const row = ui.div(c).row().wFull().gap(8).pl(4 + 16 * @as(f32, @floatFromInt(it.indent)));
                defer row.end();
                ui.text(c, it.marker, .{ .size = size, .color = th.muted, .line_height = 22 });
                const body = ui.div(c).column().grow();
                defer body.end();
                inlineText(c, it.text, .{ .size = size, .line_height = 22 });
            },
            .quote => |q| {
                const row = ui.div(c).row().wFull().gap(10).itemsStretch();
                defer row.end();
                ui.div(c).w(2).bg(th.border).end();
                const body = ui.div(c).column().grow();
                defer body.end();
                inlineText(c, q, .{ .size = size, .color = th.muted });
            },
            .code => |code| {
                const box = ui.div(c).column().wFull().rounded(10).bg(x.code).border(th.border);
                defer box.end();
                {
                    const bar = ui.div(c).row().wFull().px(12).py(4).itemsCenter();
                    defer bar.end();
                    ui.text(c, if (code.lang.len > 0) code.lang else "text", .{ .size = 11, .family = theme.mono, .color = th.muted });
                    ui.spacer(c);
                    if (widgets.iconButton(c, "doc.on.doc", "Copy code", false)) toClipboard(c, code.text);
                }
                const body = ui.div(c).column().wFull().px(12).pb(10);
                defer body.end();
                ui.text(c, keepIndent(c.alloc(), code.text), .{ .size = 12.5, .family = theme.mono, .mono = true, .wrap = true, .line_height = 19 });
            },
            .table => |rows| table(c, rows),
            .rule => ui.divider(c),
        }
    }
}

/// Wrapping drops a line's leading spaces; no-break spaces keep a program's
/// indentation. Copying uses the original.
fn keepIndent(a: std.mem.Allocator, code: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at_start = true;
    for (code) |ch| {
        if (at_start and (ch == ' ' or ch == '\t')) {
            out.appendSlice(a, if (ch == ' ') "\u{a0}" else "\u{a0}\u{a0}\u{a0}\u{a0}") catch return code;
            continue;
        }
        at_start = ch == '\n';
        out.append(a, ch) catch return code;
    }
    return out.items;
}

fn table(c: *ui.Context, rows: []const []const u8) void {
    const box = ui.div(c).column().wFull();
    defer box.end();
    // Equal columns across the width the last frame gave the table.
    const columns: f32 = @floatFromInt(std.math.clamp(std.mem.count(u8, std.mem.trim(u8, rows[0], "| "), "|") + 1, 1, 12));
    const full = if (c.rects.get(box.id())) |r| r.w else 640;
    const cell_width = @max(40, (full - 12 * (columns - 1)) / columns);
    for (rows, 0..) |row, i| {
        ui.keyInt(c, i);
        const line = ui.div(c).row().wFull().py(7).gap(12);
        {
            defer line.end();
            var cells = std.mem.splitScalar(u8, std.mem.trim(u8, row, "| "), '|');
            var j: u64 = 0;
            while (cells.next()) |cell| : (j += 1) {
                if (j == 12) break;
                ui.keyInt(c, j);
                const d = ui.div(c).column().w(cell_width);
                defer d.end();
                inlineText(c, std.mem.trim(u8, cell, " "), .{ .size = 13, .weight = if (i == 0) .semibold else .regular });
            }
        }
        ui.divider(c);
    }
}

pub fn toClipboard(c: *ui.Context, text: []const u8) void {
    c.clipboard.write(c.clipboard.ctx, text);
}

test "blocks of a typical answer" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var b: Blocks = .{ .rest = "# T\n\nline one\nline two\n- a\n  - b\n2. c\n```zig\nconst x = 1;\n\n```\n|a|b|\n|-|-|\n|1|2|\n```\nunclosed" };
    const a = arena.allocator();
    try std.testing.expectEqualStrings("T", b.next(a).?.heading.text);
    try std.testing.expectEqualStrings("line one\nline two", b.next(a).?.paragraph);
    try std.testing.expectEqualStrings("a", b.next(a).?.item.text);
    try std.testing.expectEqual(1, b.next(a).?.item.indent);
    try std.testing.expectEqualStrings("2.", b.next(a).?.item.marker);
    const code = b.next(a).?.code;
    try std.testing.expectEqualStrings("zig", code.lang);
    try std.testing.expectEqualStrings("const x = 1;", code.text);
    try std.testing.expectEqual(2, b.next(a).?.table.len);
    try std.testing.expectEqualStrings("unclosed", b.next(a).?.code.text);
    try std.testing.expect(b.next(a) == null);
}
