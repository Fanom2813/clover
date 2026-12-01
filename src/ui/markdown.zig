//! Answers drawn from Markdown: nested lists, quotes and callouts, tables,
//! code blocks with a copy button, links, and math shown as its source.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const md = @import("markdown_parse.zig");
const math = @import("math.zig");
const math_view = @import("math_view.zig");

const size = 14;

const Look = struct {
    size: f32 = size,
    line_height: f32 = 22,
    color: ?ui.Color = null,
    weight: ui.Weight = .regular,
    family: ?[]const u8 = null,
};

pub fn view(c: *ui.Context, source: []const u8) void {
    math_view.sweep(c);
    const col = ui.div(c).column().wFull().gap(8);
    defer col.end();
    const nodes = topBlocks(c, source) catch {
        ui.text(c, source, .{ .size = size, .wrap = true, .line_height = 22 });
        return;
    };
    skippable(c, nodes, .{});
}

/// Off switches the cutting, to measure what it saves.
var cut_pieces = true;

/// The top blocks of `source`, parsed piece by piece: while an answer arrives
/// the finished pieces are kept, and only the last is parsed again.
const Part = struct { end: usize, key: u64 };
const Document = struct {
    window: *ui.Context,
    id: u64,
    frame: u64,
    source: std.ArrayList(u8) = .empty,
    parts: std.ArrayList(Part) = .empty,
};
var documents: std.AutoHashMapUnmanaged(u64, Document) = .empty;

fn topBlocks(c: *ui.Context, source: []const u8) ![]const *md.Node {
    if (!keep_parsed) {
        var nodes: std.ArrayList(*md.Node) = .empty;
        var pieces: Pieces = .{ .rest = source, .whole = !cut_pieces or !cuttable(source) };
        while (pieces.next()) |piece| try nodes.appendSlice(c.alloc(), (try parsedOf(c, piece)).children.items);
        return nodes.items;
    }
    sweep(c);
    const id = c.childId("markdown-pieces");
    var key = std.hash.Wyhash.hash(@intFromPtr(c), std.mem.asBytes(&id));
    while (documents.getPtr(key)) |d| {
        if (d.window == c and d.id == id) break;
        key +%= 1;
    }
    const entry = try documents.getOrPut(gpa, key);
    if (!entry.found_existing) entry.value_ptr.* = .{ .window = c, .id = id, .frame = c.frame };
    const d = entry.value_ptr;
    d.frame = c.frame;
    const same = std.mem.eql(u8, d.source.items, source);
    const extends = !same and source.len >= d.source.items.len and std.mem.startsWith(u8, source, d.source.items);
    if (!same) {
        if (!extends or !cut_pieces or !cuttable(source)) d.parts.clearRetainingCapacity() else if (d.parts.items.len > 0) d.parts.items.len -= 1; // Only the unfinished tail changes.
        if (extends) {
            try d.source.appendSlice(gpa, source[d.source.items.len..]);
        } else {
            d.source.clearRetainingCapacity();
            try d.source.appendSlice(gpa, source);
        }
    }
    var nodes: std.ArrayList(*md.Node) = .empty;
    var at: usize = 0;
    var valid: usize = 0;
    for (d.parts.items) |part| {
        const kept = parsed.getPtr(part.key) orelse break;
        kept.frame = c.frame;
        try nodes.appendSlice(c.alloc(), kept.root.children.items);
        at = part.end;
        valid += 1;
    }
    d.parts.items.len = valid;
    var pieces: Pieces = .{ .rest = source[at..], .whole = !cut_pieces or !cuttable(source) };
    while (pieces.next()) |piece| {
        const root = try parsedOf(c, piece);
        try nodes.appendSlice(c.alloc(), root.children.items);
        at += piece.len;
        try d.parts.append(gpa, .{ .end = at, .key = parsedKey(c, piece) });
    }
    return nodes.items;
}

/// Reference links and footnotes reach across an answer, so one with them is
/// parsed whole.
fn cuttable(source: []const u8) bool {
    return std.mem.indexOf(u8, source, "]:") == null;
}

/// Pieces are at least this long.
const piece_size = 400;

/// `rest` in parts that parse alone as they would together: each cut is before
/// a heading or an unindented line of words that follows a blank line, outside
/// code fences and display math. Where it cuts depends only on what is before,
/// so a growing answer keeps its earlier pieces.
const Pieces = struct {
    rest: []const u8,
    whole: bool,

    fn next(p: *Pieces) ?[]const u8 {
        const s = p.rest;
        if (s.len == 0) return null;
        var fence: u8 = 0;
        var fence_len: usize = 0;
        var dollars = false;
        var bracket = false;
        var blank = false;
        var at: usize = 0;
        while (!p.whole and at < s.len) {
            const end = if (std.mem.indexOfScalarPos(u8, s, at, '\n')) |n| n + 1 else s.len;
            const line = s[at..end];
            const body = std.mem.trimStart(u8, line, " \t>");
            if (at >= piece_size and blank and fence == 0 and !dollars and !bracket and (line[0] == '#' or std.ascii.isAlphabetic(line[0]))) {
                p.rest = s[at..];
                return s[0..at];
            }
            blank = std.mem.trim(u8, line, " \t\r\n").len == 0;
            var n: usize = 0;
            while (n < body.len and (body[0] == '`' or body[0] == '~') and body[n] == body[0]) n += 1;
            if (fence != 0) {
                if (n >= fence_len and body[0] == fence and std.mem.trim(u8, body[n..], " \t\r\n").len == 0) fence = 0;
            } else if (n >= 3) {
                fence = body[0];
                fence_len = n;
            } else {
                if (std.mem.count(u8, line, "$$") % 2 == 1) dollars = !dollars;
                if (std.mem.startsWith(u8, body, "\\[")) bracket = true;
                if (std.mem.indexOf(u8, line, "\\]") != null) bracket = false;
            }
            at = end;
        }
        p.rest = "";
        return s;
    }
};

// The parsed form of each answer being drawn, copied tight into an arena of
// its own. One not drawn in the last frame is freed.

const gpa = std.heap.c_allocator;

/// Off switches the keeping, to measure what it saves.
var keep_parsed = true;

const Parsed = struct { arena: std.heap.ArenaAllocator, root: *md.Node, source: []const u8, window: *const ui.Context, frame: u64 };

var parsed: std.AutoHashMapUnmanaged(u64, Parsed) = .empty;
var swept: struct { window: ?*const ui.Context = null, frame: u64 = 0 } = .{};

fn parsedKey(c: *ui.Context, source: []const u8) u64 {
    var key = std.hash.Wyhash.hash(@intFromPtr(c), source);
    while (parsed.getPtr(key)) |kept| {
        if (kept.window == c and std.mem.eql(u8, kept.source, source)) return key;
        key +%= 1;
    }
    return key;
}

fn parsedOf(c: *ui.Context, source: []const u8) !*const md.Node {
    if (!keep_parsed) return md.parse(c.alloc(), source);
    sweep(c);
    const key = parsedKey(c, source);
    if (parsed.getPtr(key)) |kept| {
        kept.frame = c.frame;
        return kept.root;
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const owned = try arena.allocator().dupe(u8, source);
    const fresh = try md.parse(c.alloc(), source);
    const root = try copy(arena.allocator(), fresh);
    try parsed.put(gpa, key, .{ .arena = arena, .root = root, .source = owned, .window = c, .frame = c.frame });
    // The arena moved into the map with its allocations.
    return root;
}

fn copy(a: std.mem.Allocator, from: *const md.Node) error{OutOfMemory}!*md.Node {
    const to = try a.create(md.Node);
    to.* = .{ .kind = from.kind, .implicit = from.implicit };
    switch (to.kind) {
        .code => |lang| to.kind = .{ .code = try a.dupe(u8, lang) },
        .callout => |kind| to.kind = .{ .callout = try a.dupe(u8, kind) },
        .footnote => |label| to.kind = .{ .footnote = try a.dupe(u8, label) },
        else => {},
    }
    to.text = .fromOwnedSlice(try a.dupe(u8, from.text.items));
    to.runs = .fromOwnedSlice(try a.dupe(md.Run, from.runs.items));
    const links_to = try a.alloc([]const u8, from.links.items.len);
    for (links_to, from.links.items) |*l, url| l.* = try a.dupe(u8, url);
    to.links = .fromOwnedSlice(links_to);
    const children = try a.alloc(*md.Node, from.children.items.len);
    for (children, from.children.items) |*child, node| child.* = try copy(a, node);
    to.children = .fromOwnedSlice(children);
    return to;
}

fn sweep(c: *const ui.Context) void {
    if (swept.window == c and swept.frame == c.frame) return;
    swept = .{ .window = c, .frame = c.frame };
    var old_documents: std.ArrayList(u64) = .empty;
    defer old_documents.deinit(gpa);
    var docs = documents.iterator();
    while (docs.next()) |entry| {
        const d = entry.value_ptr;
        if (d.window == c and d.frame + 1 < c.frame) old_documents.append(gpa, entry.key_ptr.*) catch break;
    }
    for (old_documents.items) |key| {
        var d = documents.fetchRemove(key).?.value;
        d.source.deinit(gpa);
        d.parts.deinit(gpa);
    }
    var stale: [64]u64 = undefined;
    while (true) {
        var n: usize = 0;
        var it = parsed.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.window != c or e.value_ptr.frame + 1 >= c.frame) continue;
            stale[n] = e.key_ptr.*;
            n += 1;
            if (n == stale.len) break;
        }
        for (stale[0..n]) |key| {
            var gone = parsed.fetchRemove(key).?.value;
            gone.arena.deinit();
        }
        if (n < stale.len) break;
    }
}

pub fn resetParsed() void {
    var docs = documents.valueIterator();
    while (docs.next()) |d| {
        d.source.deinit(gpa);
        d.parts.deinit(gpa);
    }
    documents.clearAndFree(gpa);
    var it = parsed.valueIterator();
    while (it.next()) |e| e.arena.deinit();
    parsed.clearAndFree(gpa);
    swept = .{};
}

fn parsedBytes() usize {
    var total: usize = 0;
    var it = parsed.valueIterator();
    while (it.next()) |e| total += e.arena.queryCapacity();
    return total;
}

fn blocks(c: *ui.Context, nodes: []const *md.Node, look: Look) void {
    for (nodes, 0..) |node, i| {
        ui.keyInt(c, i);
        block(c, node, look);
    }
}

/// Off switches the skipping below, to measure what it saves.
var skip_unseen = true;

const Seen = struct { width: f32 = 0, weight: u64 = 0 };

/// Blocks of a long answer (and items of a long list): one more than half a
/// window out of view is not built, and keeps only the room it took. Not while
/// text is selected: copying needs every line of the selection.
fn skippable(c: *ui.Context, nodes: []const *md.Node, look: Look) void {
    if (!skip_unseen or nodes.len < 4) return blocks(c, nodes, look);
    for (nodes, 0..) |node, i| {
        ui.keyInt(c, i);
        const d = ui.div(c).column().wFull();
        defer d.end();
        const seen = c.state(Seen, "block");
        const weight = weightOf(node);
        if (c.rects.get(d.id())) |r| {
            const margin = c.size.h / 2;
            const far = r.y + r.h < -margin or r.y > c.size.h + margin;
            if (far and r.h > 0 and r.w == seen.width and weight == seen.weight and c.selection.anchor == null) {
                ui.div(c).h(r.h).end();
                continue;
            }
            seen.* = .{ .width = r.w, .weight = weight };
        }
        block(c, node, look);
    }
}

/// Changes when a block's content grows, so a kept height is not stale.
fn weightOf(node: *const md.Node) u64 {
    var sum: u64 = node.text.items.len + 1;
    for (node.children.items) |child| sum +%= weightOf(child) *% 31;
    return sum;
}

fn block(c: *ui.Context, node: *const md.Node, look: Look) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    switch (node.kind) {
        .paragraph => inlineText(c, node, look),
        .heading => |level| {
            const d = ui.div(c).column().wFull().pt(6);
            defer d.end();
            inlineText(c, node, .{ .size = if (level == 1) 22 else if (level == 2) 19 else 16, .line_height = 0, .family = theme.serif, .color = look.color });
        },
        .list => {
            const d = ui.div(c).column().wFull().gap(4);
            defer d.end();
            skippable(c, node.children.items, look);
        },
        .item => |item| {
            const row = ui.div(c).row().wFull().gap(8).pl(4);
            defer row.end();
            if (item.task) |done| {
                const mark = ui.div(c).column().h(22).justifyCenter();
                defer mark.end();
                // Drawn here: the portable icon set has no checkbox.
                const tick = ui.div(c).row().w(13).h(13).rounded(3).border(if (done) th.accent else th.muted).itemsCenter().justifyCenter();
                defer tick.end();
                if (done) ui.icon(c, "checkmark", .{ .size = 9, .color = th.accent });
            } else {
                const marker = if (item.number) |n| c.print("{d}.", .{n}) else "•";
                ui.text(c, marker, .{ .size = size, .color = th.muted, .line_height = 22 });
            }
            const body = ui.div(c).column().grow().minW(0).gap(4);
            defer body.end();
            blocks(c, node.children.items, look);
        },
        .quote => {
            var muted = look;
            muted.color = th.muted;
            barred(c, node, th.border, null, muted);
        },
        .callout => |kind| {
            const color = if (std.mem.eql(u8, kind, "warning")) x.warning else if (std.mem.eql(u8, kind, "caution")) th.danger else if (std.mem.eql(u8, kind, "tip")) th.success else th.accent;
            const title = c.alloc().dupe(u8, kind) catch kind;
            if (title.len > 0 and title.ptr != kind.ptr) @constCast(title)[0] = std.ascii.toUpper(title[0]);
            barred(c, node, color, title, look);
        },
        .code => |lang| codeBlock(c, if (lang.len > 0) lang else "text", node.text.items),
        .math => equation(c, node.text.items),
        .table => |columns| table(c, node, columns),
        .footnote => |label| {
            const row = ui.div(c).row().wFull().gap(8);
            defer row.end();
            ui.text(c, c.print("[{s}]", .{label}), .{ .size = 12, .color = th.muted });
            const body = ui.div(c).column().grow().minW(0).gap(4);
            defer body.end();
            blocks(c, node.children.items, .{ .size = 12, .line_height = 18, .color = th.muted });
        },
        .rule => ui.divider(c),
        .document, .row, .cell => blocks(c, node.children.items, look),
    }
}

/// A quote or callout: its blocks beside a coloured bar.
fn barred(c: *ui.Context, node: *const md.Node, color: ui.Color, title: ?[]const u8, look: Look) void {
    const row = ui.div(c).row().wFull().gap(10).itemsStretch();
    defer row.end();
    ui.div(c).w(2).bg(color).end();
    const body = ui.div(c).column().grow().minW(0).gap(8);
    defer body.end();
    if (title) |t| ui.text(c, t, .{ .size = 13, .weight = .semibold, .color = color });
    blocks(c, node.children.items, look);
}

fn spansOf(c: *ui.Context, runs: []const md.Run) []const ui.Span {
    const th = c.theme;
    const x = theme.extraOf(c);
    const spans = c.alloc().alloc(ui.Span, runs.len) catch return &.{};
    for (runs, spans) |r, *s| {
        const mono = r.style.code or r.style.math;
        s.* = .{
            .start = r.start,
            .end = r.end,
            .weight = if (r.style.bold) .bold else null,
            .italic = r.style.italic,
            .strike = r.style.strike,
            .mono = mono,
            .background = if (mono) x.row_active else null,
            .underline = r.style.link,
            .color = if (r.style.link) th.accent else null,
        };
    }
    return spans;
}

/// A block's own text, with a button under it for each link in it.
fn inlineText(c: *ui.Context, node: *const md.Node, look: Look) void {
    const d = ui.div(c).column().wFull().gap(4);
    defer d.end();
    ui.richText(c, node.text.items, spansOf(c, node.runs.items), .{
        .size = look.size,
        .line_height = look.line_height,
        .color = look.color,
        .weight = look.weight,
        .family = look.family,
        .wrap = true,
    });
    links(c, node.links.items);
}

/// Text spans cannot be clicked, so links open from here. The address itself
/// is the label: what a link says can differ from where it goes.
fn links(c: *ui.Context, urls: []const []const u8) void {
    const th = c.theme;
    for (urls, 0..) |url, i| {
        if (!openable(url)) continue;
        ui.keyInt(c, i);
        const row = ui.div(c).row().gap(5).itemsCenter().control();
        defer row.end();
        ui.icon(c, "globe", .{ .size = 11, .color = th.muted });
        ui.text(c, clipUrl(c, url), .{ .size = 11, .family = theme.mono, .color = th.muted });
        if (row.clicked()) _ = nanoui.shell.openUrl(url);
    }
}

/// Only web and mail addresses: an answer must not open files or other apps.
fn openable(url: []const u8) bool {
    for ([_][]const u8{ "https://", "http://", "mailto:" }) |scheme|
        if (std.ascii.startsWithIgnoreCase(url, scheme)) return true;
    return false;
}

fn clipUrl(c: *ui.Context, url: []const u8) []const u8 {
    var n: usize = @min(url.len, 64);
    while (n < url.len and n > 0 and url[n] & 0xc0 == 0x80) n -= 1;
    return if (n == url.len) url else c.print("{s}…", .{url[0..n]});
}

/// A typeset equation, scrolled sideways when wider than the answer; the
/// button copies its LaTeX.
fn equation(c: *ui.Context, source: []const u8) void {
    const box = ui.div(c).row().wFull().rounded(10).bg(theme.extraOf(c).code).border(c.theme.border).px(8).py(6).gap(8).itemsCenter();
    defer box.end();
    {
        const room = ui.div(c).column().grow().minW(0).itemsCenter();
        defer room.end();
        // `Div` has no method for sideways scrolling.
        room.c.node(room.index).style.scroll_x = true;
        if (!math_view.view(c, source, 18)) ui.text(c, source, .{ .size = 12.5, .family = theme.mono, .mono = true, .wrap = true });
    }
    if (widgets.iconButton(c, "doc.on.doc", "Copy LaTeX", false)) toClipboard(c, source);
}

fn codeBlock(c: *ui.Context, lang: []const u8, code: []const u8) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    const box = ui.div(c).column().wFull().rounded(10).bg(x.code).border(th.border);
    defer box.end();
    {
        const bar = ui.div(c).row().wFull().px(12).py(4).itemsCenter();
        defer bar.end();
        ui.text(c, lang, .{ .size = 11, .family = theme.mono, .color = th.muted });
        ui.spacer(c);
        if (widgets.iconButton(c, "doc.on.doc", "Copy code", false)) toClipboard(c, code);
    }
    const body = ui.div(c).column().wFull().px(12).pb(10);
    defer body.end();
    ui.text(c, keepIndent(c.alloc(), code), .{ .size = 12.5, .family = theme.mono, .mono = true, .wrap = true, .line_height = 19 });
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

fn table(c: *ui.Context, node: *const md.Node, column_count: u32) void {
    const box = ui.div(c).column().wFull();
    defer box.end();
    // Equal columns across the width the last frame gave the table.
    const shown = std.math.clamp(column_count, 1, 12);
    const columns: f32 = @floatFromInt(shown);
    const full = if (c.rects.get(box.id())) |r| r.w else 640;
    const cell_width = @max(40, (full - 12 * (columns - 1)) / columns);
    for (node.children.items, 0..) |row, i| {
        ui.keyInt(c, i);
        {
            const line = ui.div(c).row().wFull().py(7).gap(12);
            defer line.end();
            for (row.children.items[0..@min(row.children.items.len, shown)], 0..) |cell, j| {
                ui.keyInt(c, j);
                tableCell(c, cell, cell_width);
            }
        }
        ui.divider(c);
    }
}

fn tableCell(c: *ui.Context, cell: *const md.Node, width: f32) void {
    const kind = cell.kind.cell;
    const weight: ui.Weight = if (kind.header) .semibold else .regular;
    const d = ui.div(c).column().w(width);
    defer d.end();
    // Text that wraps fills its box, so only a cell that fits on one line
    // (judged by its length) can be moved to the centre or the right.
    const fits = @as(f32, @floatFromInt(cell.text.items.len)) * 8 < width and std.mem.indexOfScalar(u8, cell.text.items, '\n') == null;
    if (kind.@"align" == .left or !fits or cell.links.items.len > 0)
        return inlineText(c, cell, .{ .size = 13, .line_height = 0, .weight = weight });
    const row = ui.div(c).row().wFull();
    defer row.end();
    ui.spacer(c);
    ui.richText(c, cell.text.items, spansOf(c, cell.runs.items), .{ .size = 13, .weight = weight });
    if (kind.@"align" == .center) ui.spacer(c);
}

pub fn toClipboard(c: *ui.Context, text: []const u8) void {
    c.clipboard.write(c.clipboard.ctx, text);
}

const sample =
    \\## Results
    \\
    \\Euler: \(e^{i\pi}+1=0\), **bold**, *italic*, ~~old~~, `code` and [the site](https://ziglang.org).
    \\
    \\\[
    \\\int_0^1 x^2\,dx = \frac{1}{3}
    \\\]
    \\
    \\$$|w|=\sqrt{(-8)^2+(-8\sqrt3)^2}=\sqrt{256}=16.$$
    \\
    \\$$z_k=2\left(\cos\left(\frac{\pi}{3}+\frac{k\pi}{2}\right)+i\sin\frac{\pi}{3}\right),\quad k\in\mathbb Z$$
    \\
    \\$$\boxed{z\in\left\{1+i\sqrt3,\;-\sqrt3+i\right\}}\qquad\sum_{k=0}^{n}\binom{n}{k}=2^n$$
    \\
    \\$$f(x)=\begin{cases}x^2&x\ge0\\-x&x<0\end{cases}\quad A=\begin{pmatrix}1&2\\3&4\end{pmatrix}\quad\bar{z}=\hat{x}$$
    \\
    \\Inline: $\arg(w)=\frac{4\pi}{3}$ and $\rho^4=16$.
    \\
    \\1. Step one
    \\   ```python
    \\   def f(a):
    \\       return a
    \\   ```
    \\2. Step two
    \\   - [x] done
    \\   - [ ] todo
    \\
    \\> [!WARNING]
    \\> Careful here.
    \\
    \\| Name | Middle | Value |
    \\|:-----|:------:|------:|
    \\| one  |   a    |     1 |
    \\| two  |   b    |    22 |
;

fn sampleView(_: *u8, c: *ui.Context) void {
    const d = ui.div(c).column().wFull().p(20).bg(c.theme.background);
    defer d.end();
    view(c, sample);
}

test "pieces parse as the whole does" {
    const sample_piece = "## Title\n\nWords that go on for a while, long enough to matter here.\n\n- one\n\n  still one\n- two\n\n```py\na = 1\n\nb = 2\n```\n\n$$\n\nx\n$$\n\n\\[\n\ny\n\\]\n\n> quoted\n\n~~~~\n```\n\ntext in a fence\n~~~~\n\nAfter.\n\n";
    const source = sample_piece ++ sample_piece ++ sample_piece ++ sample_piece;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const whole = (try md.parse(a, source)).children.items;
    var together: std.ArrayList(*md.Node) = .empty;
    var pieces: Pieces = .{ .rest = source, .whole = false };
    var count: usize = 0;
    while (pieces.next()) |piece| : (count += 1) try together.appendSlice(a, (try md.parse(a, piece)).children.items);
    try std.testing.expect(count > 1);
    try std.testing.expectEqual(whole.len, together.items.len);
    for (whole, together.items) |x, y| try expectSame(x, y);
    try std.testing.expect(!cuttable("a[^1]\n\n[^1]: b"));
}

fn expectSame(x: *const md.Node, y: *const md.Node) !void {
    try std.testing.expectEqual(std.meta.activeTag(x.kind), std.meta.activeTag(y.kind));
    try std.testing.expectEqualStrings(x.text.items, y.text.items);
    try std.testing.expectEqual(x.children.items.len, y.children.items.len);
    for (x.children.items, y.children.items) |a, b| try expectSame(a, b);
}

test {
    _ = md;
    _ = math;
}

fn switching(shown: *bool, c: *ui.Context) void {
    const d = ui.div(c).column().wFull().bg(c.theme.background);
    defer d.end();
    view(c, if (shown.*) "$$\\frac{1}{2}$$\n\n$$\\sqrt{x}$$\n\n$$\\nonsense{$$" else "no math here");
}

fn longView(_: *u8, c: *ui.Context) void {
    const d = ui.div(c).column().wFull().h(c.size.h).scrollY().bg(c.theme.background);
    defer d.end();
    const filler: [200][8]u8 = comptime @splat("filler\n\n".*);
    view(c, "first paragraph\n\n" ++ @as(*const [1600]u8, @ptrCast(&filler)) ++ "the very last");
}

test "a block far out of view is not built until scrolled to" {
    theme.registerFonts();
    var unused: u8 = 0;
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&unused, longView), .{ .width = 500, .height = 400 });
    defer t.deinit();
    t.settle(1);
    // The first frame measures; skipping starts with the next.
    t.frame();
    try std.testing.expect(t.hasText("first paragraph") and !t.hasText("the very last"));
    const before = t.ctx.nodes.items.len;
    for (0..40) |_| {
        t.scroll(200, 200, -1000);
        t.settle(1);
    }
    if (!t.hasText("the very last")) {
        // The wheel's direction is the platform's.
        for (0..80) |_| {
            t.scroll(200, 200, 1000);
            t.settle(1);
        }
    }
    try std.testing.expect(t.hasText("the very last") and !t.hasText("first paragraph"));
    try std.testing.expect(before < 800);
}

test "a layout is freed once its equation is no longer drawn" {
    theme.registerFonts();
    math_view.reset();
    resetParsed();
    defer math_view.reset();
    var shown = true;
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&shown, switching), .{ .width = 500, .height = 400 });
    defer t.deinit();
    t.settle(1);
    try std.testing.expectEqual(3, math_view.count());
    // What RaTeX cannot read is shown as written.
    try std.testing.expect(t.containsText("nonsense"));
    shown = false;
    for (0..3) |_| t.frame();
    try std.testing.expectEqual(0, math_view.count());
    // The parsed Markdown of the old text went with them.
    try std.testing.expectEqual(1, parsed.count());
    resetParsed();
}

test "an answer is drawn without its markers" {
    theme.registerFonts();
    var unused: u8 = 0;
    var t: ui.Tester = undefined;
    try t.init(std.testing.allocator, .init(&unused, sampleView), .{ .width = 720, .height = 1300 });
    defer t.deinit();
    t.settle(1);
    for ([_][]const u8{ "Results", "Step one", "Warning", "Careful here.", "https://ziglang.org", "python" }) |s|
        std.testing.expect(t.hasText(s)) catch |e| {
            std.debug.print("not drawn: {s}\n", .{s});
            return e;
        };
    try std.testing.expect(!t.containsText("**") and !t.containsText("~~") and !t.containsText("[!"));
    if (std.c.getenv("CLOVER_SHOTS")) |out| {
        var buf: [512]u8 = undefined;
        try t.screenshot(try std.fmt.bufPrint(&buf, "{s}/markdown.png", .{std.mem.span(out)}));
    }
}

const bench_text =
    \\## Step
    \\
    \\Write the number in **polar form**, with $r=|w|$ and `arg(w)`:
    \\
    \\- first the [modulus](https://example.com), then the angle
    \\- then $\theta=\frac{4\pi}{3}$
    \\
    \\```python
    \\def roots(w, n):
    \\    return [w ** (1 / n)]
    \\```
    \\
    \\| k | root |
    \\|---|------|
    \\| 0 | $1+i\sqrt3$ |
    \\
    \\
;
const bench_math =
    \\$$|w|=\sqrt{(-8)^2+(-8\sqrt3)^2}=\sqrt{256}=16.$$
    \\
    \\$$z_k=2\left(\cos\left(\frac{\pi}{3}+\frac{k\pi}{2}\right)+i\sin\left(\frac{\pi}{3}+\frac{k\pi}{2}\right)\right)$$
    \\
    \\
;

fn benchView(source: *[]const u8, c: *ui.Context) void {
    const d = ui.div(c).column().wFull().h(c.size.h).scrollY().bg(c.theme.background);
    defer d.end();
    view(c, source.*);
}

fn microseconds() f64 {
    return @as(f64, @floatFromInt(std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds)) / 1000;
}

// `CLOVER_BENCH=1 zig build test -Doptimize=ReleaseSmall -Dshots=true`
test "markdown benchmarks when asked" {
    if (std.c.getenv("CLOVER_BENCH") == null) return error.SkipZigTest;
    theme.registerFonts();
    math_view.reset();
    defer math_view.reset();

    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    for ([_]usize{ 1, 8, 32 }) |n| {
        for ([_]struct { []const u8, []const u8 }{ .{ "prose", bench_text }, .{ "math", bench_math } }) |kind| {
            const source = try repeated(std.testing.allocator, kind[1], n);
            defer std.testing.allocator.free(source);
            const start = microseconds();
            for (0..200) |_| {
                _ = arena.reset(.retain_capacity);
                _ = try md.parse(arena.allocator(), source);
            }
            const parse_us = (microseconds() - start) / 200;
            const parse_kib = arena.queryCapacity() / 1024;

            // Every formula its own, as in a real answer.
            var unique: std.ArrayList(u8) = .empty;
            defer unique.deinit(std.testing.allocator);
            var it = std.mem.splitSequence(u8, source, "$$");
            var part: usize = 0;
            while (it.next()) |piece| : (part += 1) {
                if (part > 0) try unique.appendSlice(std.testing.allocator, "$$");
                try unique.appendSlice(std.testing.allocator, piece);
                if (part % 2 == 1) try unique.print(std.testing.allocator, "+{d}", .{part});
            }
            for ([_]bool{ false, true, false, true }) |keep| {
                keep_parsed = keep;
                resetParsed();
                var shown: []const u8 = unique.items;
                var t: ui.Tester = undefined;
                try t.init(std.testing.allocator, .init(&shown, benchView), .{ .width = 760, .height = 800 });
                defer t.deinit();
                math_view.reset();
                var start2 = microseconds();
                t.frame();
                const first_us = microseconds() - start2;
                t.settle(1);
                for (0..5) |_| t.frame();
                start2 = microseconds();
                for (0..60) |_| t.frame();
                const frame_us = (microseconds() - start2) / 60;
                std.debug.print("BENCH {s} x{d} keep={}: parse {d:.0} us ({d} KiB), first {d:.0} us, frame {d:.0} us, boxes {d}, equations kept {d}, kept {d} B\n", .{ kind[0], n, keep, parse_us, parse_kib, first_us, frame_us, t.ctx.nodes.items.len, math_view.count(), parsedBytes() });
            }
            keep_parsed = true;
        }
    }

    // An answer arriving in 40-byte pieces, a frame for each.
    const whole = try repeated(std.testing.allocator, bench_text ++ bench_math, 24);
    defer std.testing.allocator.free(whole);
    for ([_]bool{ false, true }) |cut| {
        cut_pieces = cut;
        resetParsed();
        var shown: []const u8 = "";
        var t: ui.Tester = undefined;
        try t.init(std.testing.allocator, .init(&shown, benchView), .{ .width = 760, .height = 800 });
        defer t.deinit();
        var at: usize = 0;
        var quarter: usize = 0;
        var spent: f64 = 0;
        var frames: usize = 0;
        var worst: f64 = 0;
        while (at < whole.len) {
            at = @min(at + 40, whole.len);
            shown = whole[0..at];
            const start = microseconds();
            t.frame();
            const took = microseconds() - start;
            spent += took;
            worst = @max(worst, took);
            frames += 1;
            if (at * 4 >= whole.len * (quarter + 1)) {
                std.debug.print("BENCH stream cut={} to {d} B: mean {d:.0} us, worst {d:.0} us per frame\n", .{ cut, at, spent / @as(f64, @floatFromInt(frames)), worst });
                quarter += 1;
                spent = 0;
                frames = 0;
                worst = 0;
            }
        }
    }
    cut_pieces = true;
}

fn repeated(a: std.mem.Allocator, s: []const u8, n: usize) ![]u8 {
    const out = try a.alloc(u8, s.len * n);
    for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
    return out;
}

test "parsed cache checks source identity and isolates windows" {
    theme.registerFonts();
    resetParsed();
    defer resetParsed();
    var unused: u8 = 0;
    var one: ui.Tester = undefined;
    try one.init(std.testing.allocator, .init(&unused, sampleView), .{ .width = 500, .height = 400 });
    defer one.deinit();
    var two: ui.Tester = undefined;
    try two.init(std.testing.allocator, .init(&unused, sampleView), .{ .width = 500, .height = 400 });
    defer two.deinit();
    const first = try parsedOf(&one.ctx, "first");
    const first_key = parsedKey(&one.ctx, "first");
    const occupied = parsed.fetchRemove(first_key).?.value;
    const collision = parsedKey(&one.ctx, "second");
    try parsed.put(gpa, collision, occupied);
    const second = try parsedOf(&one.ctx, "second");
    try std.testing.expect(first != second);
    try std.testing.expectEqualStrings("second", second.children.items[0].text.items);
    const other_window = try parsedOf(&two.ctx, "second");
    try std.testing.expect(other_window != second);
    try std.testing.expectEqual(second, try parsedOf(&one.ctx, "second"));
}
