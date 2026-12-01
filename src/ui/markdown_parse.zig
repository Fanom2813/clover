//! Markdown read by md4c into a tree of blocks, with no knowledge of how it
//! is drawn. Everything is allocated in the given arena.
const std = @import("std");
const c = @import("md4c");
const math = @import("math.zig");

pub const Style = packed struct {
    bold: bool = false,
    italic: bool = false,
    strike: bool = false,
    code: bool = false,
    math: bool = false,
    link: bool = false,
    /// With `math`: a `$$` equation, split into its own block.
    display: bool = false,
};

/// A styled byte range of a node's text. In order, never overlapping.
pub const Run = struct { start: u32, end: u32, style: Style };

pub const Align = enum { left, center, right };

pub const Kind = union(enum) {
    document,
    paragraph,
    heading: u8,
    quote,
    /// `note`, `tip`, `important`, `warning` or `caution`.
    callout: []const u8,
    list,
    item: struct { number: ?u32, task: ?bool },
    code: []const u8,
    /// A display equation standing alone, as its LaTeX source.
    math,
    table: u32,
    row,
    cell: struct { header: bool, @"align": Align },
    footnote: []const u8,
    rule,
};

pub const Node = struct {
    kind: Kind,
    text: std.ArrayList(u8) = .empty,
    runs: std.ArrayList(Run) = .empty,
    links: std.ArrayList([]const u8) = .empty,
    children: std.ArrayList(*Node) = .empty,
    /// A paragraph md4c did not report: the text of a tight list item.
    implicit: bool = false,
};

/// Deeper blocks are folded into their parent, so hostile input cannot make
/// drawing recurse without bound.
const max_depth = 16;

const flags = c.MD_FLAG_TABLES | c.MD_FLAG_STRIKETHROUGH | c.MD_FLAG_TASKLISTS |
    c.MD_FLAG_LATEXMATHSPANS | c.MD_FLAG_PERMISSIVEAUTOLINKS | c.MD_FLAG_ADMONITIONS |
    c.MD_FLAG_FOOTNOTES | c.MD_FLAG_NOHTML;

pub fn parse(a: std.mem.Allocator, source: []const u8) error{ OutOfMemory, Parse }!*Node {
    const src = try dollarMath(a, source);
    const root = try a.create(Node);
    root.* = .{ .kind = .document };
    var b: Builder = .{ .a = a };
    try b.stack.append(a, root);
    var parser = std.mem.zeroes(c.MD_PARSER);
    parser.flags = flags;
    parser.enter_block = @ptrCast(&Builder.enterBlock);
    parser.leave_block = @ptrCast(&Builder.leaveBlock);
    parser.enter_span = @ptrCast(&Builder.enterSpan);
    parser.leave_span = @ptrCast(&Builder.leaveSpan);
    parser.text = @ptrCast(&Builder.onText);
    if (c.md_parse(src.ptr, std.math.cast(c.MD_SIZE, src.len) orelse return error.Parse, &parser, &b) != 0)
        return if (b.failed) error.OutOfMemory else error.Parse;
    return root;
}

const Builder = struct {
    a: std.mem.Allocator,
    stack: std.ArrayList(*Node) = .empty,
    /// One entry for each open list: the next number, or null for bullets.
    lists: std.ArrayList(?u32) = .empty,
    /// One entry for each open block: whether it pushed a node.
    pushed: std.ArrayList(bool) = .empty,
    bold: u32 = 0,
    italic: u32 = 0,
    strike: u32 = 0,
    code: u32 = 0,
    math: u32 = 0,
    link: u32 = 0,
    display: u32 = 0,
    /// The source of the equation being read.
    equation: std.ArrayList(u8) = .empty,
    failed: bool = false,

    fn top(b: *Builder) *Node {
        return b.stack.items[b.stack.items.len - 1];
    }

    fn fail(b: *Builder) c_int {
        b.failed = true;
        return 1;
    }

    fn open(b: *Builder, kind: Kind) !*Node {
        const n = try b.a.create(Node);
        n.* = .{ .kind = kind };
        try b.top().children.append(b.a, n);
        return n;
    }

    /// Where inline content goes: the open leaf, or a paragraph made for it.
    fn leaf(b: *Builder) !*Node {
        const t = b.top();
        switch (t.kind) {
            .paragraph, .heading, .code, .math, .cell => return t,
            else => {},
        }
        if (t.children.getLastOrNull()) |last| if (last.implicit) return last;
        const n = try b.open(.paragraph);
        n.implicit = true;
        return n;
    }

    fn append(b: *Builder, s: []const u8) !void {
        if (s.len == 0) return;
        const n = try b.leaf();
        const start: u32 = @intCast(n.text.items.len);
        try n.text.appendSlice(b.a, s);
        const style: Style = .{ .bold = b.bold > 0, .italic = b.italic > 0, .strike = b.strike > 0, .code = b.code > 0, .math = b.math > 0, .link = b.link > 0, .display = b.display > 0 };
        if (style == Style{}) return;
        const end: u32 = @intCast(n.text.items.len);
        if (n.runs.items.len > 0) {
            const last = &n.runs.items[n.runs.items.len - 1];
            if (last.end == start and last.style == style and !style.display) {
                last.end = end;
                return;
            }
        }
        try n.runs.append(b.a, .{ .start = start, .end = end, .style = style });
    }

    fn string(b: *Builder, attr: c.MD_ATTRIBUTE) ![]const u8 {
        if (attr.size == 0) return "";
        return b.a.dupe(u8, attr.text[0..attr.size]);
    }

    fn detailOf(comptime T: type, detail: ?*anyopaque) *const T {
        return @ptrCast(@alignCast(detail.?));
    }

    fn enterBlock(kind: c.MD_BLOCKTYPE, detail: ?*anyopaque, user: ?*anyopaque) callconv(.c) c_int {
        const b: *Builder = @ptrCast(@alignCast(user.?));
        b.enter(kind, detail) catch return b.fail();
        return 0;
    }

    fn enter(b: *Builder, kind: c.MD_BLOCKTYPE, detail: ?*anyopaque) !void {
        const node: ?Kind = switch (kind) {
            c.MD_BLOCK_UL => blk: {
                try b.lists.append(b.a, null);
                break :blk .list;
            },
            c.MD_BLOCK_OL => blk: {
                try b.lists.append(b.a, detailOf(c.MD_BLOCK_OL_DETAIL, detail).start);
                break :blk .list;
            },
            c.MD_BLOCK_LI => blk: {
                const d = detailOf(c.MD_BLOCK_LI_DETAIL, detail);
                const next = &b.lists.items[b.lists.items.len - 1];
                const number = next.*;
                if (number) |v| next.* = v +| 1;
                break :blk .{ .item = .{ .number = number, .task = if (d.is_task != 0) d.task_mark != ' ' else null } };
            },
            c.MD_BLOCK_QUOTE => .quote,
            c.MD_BLOCK_ADMONITION => .{ .callout = try b.string(detailOf(c.MD_BLOCK_ADMONITION_DETAIL, detail).type) },
            c.MD_BLOCK_HR => .rule,
            c.MD_BLOCK_H => .{ .heading = @intCast(detailOf(c.MD_BLOCK_H_DETAIL, detail).level) },
            c.MD_BLOCK_CODE => .{ .code = try b.string(detailOf(c.MD_BLOCK_CODE_DETAIL, detail).lang) },
            c.MD_BLOCK_P => .paragraph,
            c.MD_BLOCK_TABLE => .{ .table = detailOf(c.MD_BLOCK_TABLE_DETAIL, detail).col_count },
            c.MD_BLOCK_TR => .row,
            c.MD_BLOCK_TH, c.MD_BLOCK_TD => .{ .cell = .{
                .header = kind == c.MD_BLOCK_TH,
                .@"align" = switch (detailOf(c.MD_BLOCK_TD_DETAIL, detail).@"align") {
                    c.MD_ALIGN_CENTER => .center,
                    c.MD_ALIGN_RIGHT => .right,
                    else => .left,
                },
            } },
            c.MD_BLOCK_FOOTNOTE_DEF => .{ .footnote = try b.string(detailOf(c.MD_BLOCK_FOOTNOTE_DEF_DETAIL, detail).label) },
            else => null,
        };
        const push = node != null and b.stack.items.len < max_depth;
        if (push) try b.stack.append(b.a, try b.open(node.?));
        try b.pushed.append(b.a, push);
    }

    fn leaveBlock(kind: c.MD_BLOCKTYPE, _: ?*anyopaque, user: ?*anyopaque) callconv(.c) c_int {
        const b: *Builder = @ptrCast(@alignCast(user.?));
        if (kind == c.MD_BLOCK_UL or kind == c.MD_BLOCK_OL) _ = b.lists.pop();
        if (b.pushed.pop().?) {
            const n = b.stack.pop().?;
            // Code ends with the newline of its last line.
            if (n.kind == .code and std.mem.endsWith(u8, n.text.items, "\n")) _ = n.text.pop();
            if (n.kind == .paragraph) b.splitMath(n) catch return b.fail();
            // A tight item's text has no paragraph of its own to leave.
            var i = n.children.items.len;
            while (i > 0) {
                i -= 1;
                const child = n.children.items[i];
                if (!child.implicit) continue;
                b.stack.append(b.a, n) catch return b.fail();
                defer _ = b.stack.pop();
                b.splitMath(child) catch return b.fail();
            }
        }
        return 0;
    }

    /// A paragraph holding display equations becomes the text before, each
    /// equation as a block of its own, and the text after.
    fn splitMath(b: *Builder, n: *Node) !void {
        for (n.runs.items) |r| {
            if (r.style.display) break;
        } else return;
        const parent = b.top();
        const at = std.mem.indexOfScalar(*Node, parent.children.items, n) orelse return;
        var parts: std.ArrayList(*Node) = .empty;
        var from: u32 = 0;
        for (n.runs.items) |r| {
            if (!r.style.display) continue;
            try b.slice(&parts, n, from, r.start);
            const m = try b.a.create(Node);
            m.* = .{ .kind = .math };
            try m.text.appendSlice(b.a, std.mem.trim(u8, n.text.items[r.start..r.end], " \n"));
            try parts.append(b.a, m);
            from = r.end;
        }
        try b.slice(&parts, n, from, @intCast(n.text.items.len));
        // Links are listed once, under the last piece.
        if (n.links.items.len > 0) {
            const last = try b.a.create(Node);
            last.* = .{ .kind = .paragraph, .links = n.links };
            try parts.append(b.a, last);
        }
        try parent.children.replaceRange(b.a, at, 1, parts.items);
    }

    /// The text of `n` from `from` to `to` as a paragraph, if it has any.
    fn slice(b: *Builder, parts: *std.ArrayList(*Node), n: *const Node, from: u32, to: u32) !void {
        const text = n.text.items[from..to];
        const kept = std.mem.trim(u8, text, " \n");
        if (kept.len == 0) return;
        const start = from + @as(u32, @intCast(@intFromPtr(kept.ptr) - @intFromPtr(text.ptr)));
        const end = start + @as(u32, @intCast(kept.len));
        const piece = try b.a.create(Node);
        piece.* = .{ .kind = .paragraph };
        try piece.text.appendSlice(b.a, kept);
        for (n.runs.items) |r| {
            if (r.end <= start or r.start >= end) continue;
            try piece.runs.append(b.a, .{ .start = @max(r.start, start) - start, .end = @min(r.end, end) - start, .style = r.style });
        }
        try parts.append(b.a, piece);
    }

    fn enterSpan(kind: c.MD_SPANTYPE, detail: ?*anyopaque, user: ?*anyopaque) callconv(.c) c_int {
        const b: *Builder = @ptrCast(@alignCast(user.?));
        b.span(kind, detail, true) catch return b.fail();
        return 0;
    }

    fn leaveSpan(kind: c.MD_SPANTYPE, detail: ?*anyopaque, user: ?*anyopaque) callconv(.c) c_int {
        const b: *Builder = @ptrCast(@alignCast(user.?));
        b.span(kind, detail, false) catch return b.fail();
        return 0;
    }

    fn span(b: *Builder, kind: c.MD_SPANTYPE, detail: ?*anyopaque, entering: bool) !void {
        const count: *u32 = switch (kind) {
            c.MD_SPAN_STRONG => &b.bold,
            c.MD_SPAN_EM => &b.italic,
            c.MD_SPAN_DEL => &b.strike,
            c.MD_SPAN_CODE => &b.code,
            c.MD_SPAN_LATEXMATH, c.MD_SPAN_LATEXMATH_DISPLAY => &b.math,
            c.MD_SPAN_A, c.MD_SPAN_IMG => &b.link,
            c.MD_SPAN_FOOTNOTE_REF => {
                if (entering) {
                    try b.append("[");
                    try b.append(try b.string(detailOf(c.MD_SPAN_FOOTNOTE_REF_DETAIL, detail).label));
                    try b.append("]");
                }
                return;
            },
            else => return,
        };
        if (entering) {
            count.* += 1;
            const url = switch (kind) {
                c.MD_SPAN_A => try b.string(detailOf(c.MD_SPAN_A_DETAIL, detail).href),
                // Images are not fetched: they are shown as links.
                c.MD_SPAN_IMG => try b.string(detailOf(c.MD_SPAN_IMG_DETAIL, detail).src),
                else => "",
            };
            if (url.len > 0) try (try b.leaf()).links.append(b.a, url);
        }
        const is_math = kind == c.MD_SPAN_LATEXMATH or kind == c.MD_SPAN_LATEXMATH_DISPLAY;
        if (is_math and entering) b.equation.clearRetainingCapacity();
        if (is_math and !entering) {
            // A display equation keeps its source, to be typeset.
            if (kind == c.MD_SPAN_LATEXMATH_DISPLAY) {
                b.display += 1;
                defer b.display -= 1;
                try b.append(b.equation.items);
            } else try b.append(try math.plain(b.a, b.equation.items));
        }
        if (!entering) count.* -= 1;
    }

    fn onText(kind: c.MD_TEXTTYPE, ptr: [*c]const u8, len: c.MD_SIZE, user: ?*anyopaque) callconv(.c) c_int {
        const b: *Builder = @ptrCast(@alignCast(user.?));
        b.textOf(kind, if (len == 0) "" else ptr[0..len]) catch return b.fail();
        return 0;
    }

    fn textOf(b: *Builder, kind: c.MD_TEXTTYPE, s: []const u8) !void {
        if (b.math > 0) {
            const breaks = kind == c.MD_TEXT_BR or kind == c.MD_TEXT_SOFTBR;
            return b.equation.appendSlice(b.a, if (breaks) " " else s);
        }
        switch (kind) {
            c.MD_TEXT_NULLCHAR => try b.append("\u{fffd}"),
            // Single newlines are kept, as chat answers mean them.
            c.MD_TEXT_BR, c.MD_TEXT_SOFTBR => try b.append("\n"),
            c.MD_TEXT_ENTITY => {
                var buf: [4]u8 = undefined;
                try b.append(entity(s, &buf) orelse s);
            },
            c.MD_TEXT_NORMAL => {
                // Raw HTML is shown as text, except the line break models use.
                var rest = s;
                while (std.mem.indexOf(u8, rest, "<br")) |i| {
                    const end = std.mem.indexOfScalarPos(u8, rest, i, '>') orelse break;
                    if (std.mem.trim(u8, rest[i + 3 .. end], " /").len != 0) break;
                    try b.append(rest[0..i]);
                    try b.append("\n");
                    rest = rest[end + 1 ..];
                }
                try b.append(rest);
            },
            else => try b.append(s),
        }
    }
};

/// The character a common or numeric entity stands for.
fn entity(s: []const u8, buf: *[4]u8) ?[]const u8 {
    if (s.len < 3) return null;
    const name = s[1 .. s.len - 1];
    const named = std.StaticStringMap([]const u8).initComptime(.{
        .{ "amp", "&" },  .{ "lt", "<" },        .{ "gt", ">" }, .{ "quot", "\"" },
        .{ "apos", "'" }, .{ "nbsp", "\u{a0}" },
        .{ "mdash", "—" },
        .{ "ndash", "–" },
        .{ "hellip", "…" },
        .{ "times", "×" },
        .{ "rarr", "→" },
        .{ "larr", "←" },
        .{ "le", "≤" },
        .{ "ge", "≥" },
        .{ "copy", "©" },
        .{ "deg", "°" },
    });
    if (named.get(name)) |v| return v;
    if (name.len < 2 or name[0] != '#') return null;
    const hex = name[1] == 'x' or name[1] == 'X';
    const code = std.fmt.parseInt(u21, name[if (hex) 2 else 1..], if (hex) 16 else 10) catch return null;
    const n = std.unicode.utf8Encode(code, buf) catch return null;
    return buf[0..n];
}

/// `\(x\)` and `\[x\]`, which many models write, as the `$x$` and `$$x$$`
/// md4c knows. Code is left alone, as is a `\[` that does not start a line
/// (an escaped bracket) and any delimiter still missing its other half.
pub fn dollarMath(a: std.mem.Allocator, src: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, src, "\\(") == null and std.mem.indexOf(u8, src, "\\[") == null and std.mem.indexOf(u8, src, "$$") == null) return src;
    var out: std.ArrayList(u8) = .empty;
    var fence: []const u8 = "";
    var i: usize = 0;
    while (i < src.len) {
        if (i == 0 or src[i - 1] == '\n') {
            const end = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
            const line = std.mem.trimStart(u8, src[i..end], " \t>");
            const mark = fenceOf(line);
            if (fence.len > 0 or mark.len > 0) {
                if (fence.len == 0) {
                    fence = mark;
                } else if (mark.len >= fence.len and mark[0] == fence[0] and std.mem.trim(u8, line[mark.len..], " \t\r").len == 0) {
                    fence = "";
                }
                const next = @min(end + 1, src.len);
                try out.appendSlice(a, src[i..next]);
                i = next;
                continue;
            }
        }
        if (src[i] == '`') {
            // A code span ends at a run of as many backticks.
            var n: usize = 1;
            while (i + n < src.len and src[i + n] == '`') n += 1;
            var j = i + n;
            const close: ?usize = while (std.mem.indexOfScalarPos(u8, src, j, '`')) |k| {
                var m: usize = 1;
                while (k + m < src.len and src[k + m] == '`') m += 1;
                if (m == n) break k + m;
                j = k + m;
            } else null;
            const next = close orelse i + n;
            try out.appendSlice(a, src[i..next]);
            i = next;
            continue;
        }
        // A `$$` equation goes on one line, so that none of its lines can
        // be read as a list or a heading.
        if (src[i] == '$' and i + 1 < src.len and src[i + 1] == '$' and startsLine(src, i)) {
            if (std.mem.indexOfPos(u8, src, i + 2, "$$")) |end| {
                if (std.mem.indexOf(u8, src[i + 2 .. end], "\n\n") == null) {
                    try out.appendSlice(a, "$$");
                    try appendOneLine(a, &out, src[i + 2 .. end]);
                    try out.appendSlice(a, "$$");
                    i = end + 2;
                    continue;
                }
            }
        }
        if (src[i] == '\\' and i + 1 < src.len) {
            const display = src[i + 1] == '[';
            if (src[i + 1] == '(' or (display and startsLine(src, i))) {
                if (std.mem.indexOfPos(u8, src, i + 2, if (display) "\\]" else "\\)")) |end| {
                    const inner = std.mem.trim(u8, src[i + 2 .. end], " \t\r\n");
                    // A blank line means these were not one equation.
                    if (inner.len > 0 and std.mem.indexOf(u8, inner, "\n\n") == null) {
                        const d = if (display) "$$" else "$";
                        try out.appendSlice(a, d);
                        try appendOneLine(a, &out, inner);
                        try out.appendSlice(a, d);
                        i = end + 2;
                        continue;
                    }
                }
            }
            try out.appendSlice(a, src[i .. i + 2]);
            i += 2;
            continue;
        }
        try out.append(a, src[i]);
        i += 1;
    }
    return out.items;
}

fn appendOneLine(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, s, " \t\r\n"), '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(a, ' ');
        first = false;
        // Inside a quote each line carries its marker.
        try out.appendSlice(a, std.mem.trim(u8, std.mem.trimStart(u8, line, " \t>"), " \r"));
    }
}

fn fenceOf(line: []const u8) []const u8 {
    if (line.len < 3 or (line[0] != '`' and line[0] != '~')) return "";
    var n: usize = 1;
    while (n < line.len and line[n] == line[0]) n += 1;
    return if (n >= 3) line[0..n] else "";
}

fn startsLine(src: []const u8, at: usize) bool {
    const from = if (std.mem.lastIndexOfScalar(u8, src[0..at], '\n')) |n| n + 1 else 0;
    return std.mem.indexOfNone(u8, src[from..at], " \t>") == null;
}

test "math delimiters outside code become dollars" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a $x^2$ b\n\n$$y$$", try dollarMath(a, "a \\( x^2 \\) b\n\n\\[\ny\n\\]"));
    for ([_][]const u8{ "`\\(x\\)`", "```\n\\(x\\)\n```", "~~~~\n```\n\\[x\\]", "see \\[1\\]", "open \\( x" }) |same|
        try std.testing.expectEqualStrings(same, try dollarMath(a, same));
}

test "blocks nest, and a tight item keeps its order" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(),
        \\3. one
        \\   ```py
        \\   x = 1
        \\   ```
        \\4. - [x] ~~old~~ [site](https://example.com) &amp;<br>**b**
        \\
        \\> [!WARNING]
        \\> careful
        \\
        \\| a | b |
        \\|:-:|--:|
        \\| $x$ | 2 |
        \\
        \\\[
        \\E = mc^2
        \\\]
    );
    const blocks = root.children.items;
    try std.testing.expectEqual(4, blocks.len);
    const first = blocks[0].children.items[0];
    try std.testing.expectEqual(3, first.kind.item.number.?);
    try std.testing.expectEqualStrings("one", first.children.items[0].text.items);
    try std.testing.expectEqualStrings("py", first.children.items[1].kind.code);
    try std.testing.expectEqualStrings("x = 1", first.children.items[1].text.items);
    const task = blocks[0].children.items[1].children.items[0].children.items[0];
    try std.testing.expect(task.kind.item.task.?);
    const line = task.children.items[0];
    try std.testing.expectEqualStrings("old site &\nb", line.text.items);
    try std.testing.expectEqualStrings("https://example.com", line.links.items[0]);
    try std.testing.expect(line.runs.items[0].style.strike and line.runs.items[1].style.link);
    try std.testing.expectEqualStrings("warning", blocks[1].kind.callout);
    try std.testing.expectEqual(2, blocks[2].kind.table);
    const body = blocks[2].children.items[1];
    try std.testing.expect(body.children.items[0].runs.items[0].style.math);
    try std.testing.expectEqualStrings("x", body.children.items[0].text.items);
    try std.testing.expectEqual(.right, body.children.items[1].kind.cell.@"align");
    try std.testing.expect(blocks[3].kind == .math);
    try std.testing.expectEqualStrings("E = mc^2", blocks[3].text.items);
}

test "half-streamed and hostile input still parses" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const quotes: [400]u8 = @splat('>');
    var dashes: [800]u8 = undefined;
    for (&dashes, 0..) |*d, i| d.* = if (i % 2 == 0) '-' else ' ';
    for ([_][]const u8{ "", "**bo", "```js\nlet a", "$$\n\\frac{", "| a |\n|--", "[l](http://", "\\[", &quotes, &dashes, "a\x00b" }) |s|
        _ = try parse(a, s);
    const whole = "# T\n\\(a\\) `c` ~~d~~\n- [ ] e\n\n|f|\n|-|\n|g|\n```\nh\n```\n[^1]\n\n[^1]: n";
    for (0..whole.len + 1) |n| _ = try parse(a, whole[0..n]);
}

test "display math splits from the text around it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(), "so:\n$$\n|w|=2\n+ 1\n$$\nthen $x^2$\n\n- item\n  $$a$$");
    const blocks = root.children.items;
    try std.testing.expectEqualStrings("so:", blocks[0].text.items);
    try std.testing.expect(blocks[1].kind == .math);
    try std.testing.expectEqualStrings("|w|=2 + 1", blocks[1].text.items);
    try std.testing.expectEqualStrings("then x²", blocks[2].text.items);
    const item = blocks[3].children.items[0];
    try std.testing.expect(item.children.items[item.children.items.len - 1].kind == .math);
}
