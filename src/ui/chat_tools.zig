//! The tools an answer called, as T3 Code's work log: one quiet row each,
//! with how it went (a turning ring while it runs, a check when done, a
//! red cross when it failed), opening onto what it was given and gave back.
const std = @import("std");
const ui = @import("nanoui").ui;
const theme = @import("theme.zig");
const anim = @import("anim.zig");
const history = @import("../core/history.zig");
const util = @import("../core/util.zig");
const App = @import("../app.zig").App;

const Disclosure = struct { open: bool = false };

const Status = enum { running, done, failed, skipped };

/// The calls of the answer at `messages[i]`, each with its result if one
/// came (the tool messages that follow it).
pub fn calls(c: *ui.Context, app: *App, messages: []const history.Message, i: usize) void {
    const m = messages[i];
    // The results follow the answer, one per call, until the next answer.
    var end = i + 1;
    while (end < messages.len and messages[end].role == .tool) end += 1;
    const results = messages[i + 1 .. end];
    // Still running if nothing but its results has come since.
    const live = app.liveHere() and end == messages.len;
    const col = ui.div(c).column().wFull().gap(2);
    defer col.end();
    for (m.calls, 0..) |call, j| {
        ui.keyInt(c, j);
        const result = find(results, call, j);
        const status: Status = if (result) |r| (if (r.is_error) .failed else .done) else if (live) .running else .skipped;
        const d = describe(c, call);
        row(c, .{
            .verb = d.verb,
            .what = d.what,
            .input = call.arguments,
            .output = if (result) |r| r.content else null,
            .status = status,
        });
    }
}

/// What an installed agent did with its own tools. `live`: the answer is
/// still coming, so a step without its end is running, not cut short.
pub fn steps(c: *ui.Context, list: []const history.Step, live: bool) void {
    ui.key(c, "steps");
    const col = ui.div(c).column().wFull().gap(2);
    defer col.end();
    for (list, 0..) |st, j| {
        if (st.id.len > 0) ui.key(c, st.id) else ui.keyInt(c, j);
        row(c, .{
            .verb = st.verb,
            .what = firstLine(st.what),
            // A command or the files, in full, when it has more than a line.
            .input = if (std.mem.indexOfScalar(u8, st.what, '\n') != null) st.what else "",
            .output = if (st.done) st.output else null,
            .status = if (st.failed) .failed else if (st.done) .done else if (live) .running else .skipped,
        });
    }
}

fn firstLine(text: []const u8) []const u8 {
    const t = std.mem.trim(u8, text, " \n");
    return t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len];
}

/// One row of the work log, whoever ran it.
const Entry = struct {
    verb: []const u8,
    what: []const u8,
    /// Shown when opened, if not empty.
    input: []const u8 = "",
    /// Null while it has not ended.
    output: ?[]const u8 = null,
    status: Status,
};

fn find(results: []const history.Message, call: history.ToolCall, j: usize) ?history.Message {
    for (results) |r| if (call.id.len > 0 and std.mem.eql(u8, r.call_id, call.id)) return r;
    // Calls without ids are answered in order.
    if (call.id.len == 0 and j < results.len) return results[j];
    return null;
}

/// What the call did, in a word, and on what.
fn describe(c: *ui.Context, call: history.ToolCall) struct { verb: []const u8, what: []const u8 } {
    const verbs = [_]struct { name: []const u8, verb: []const u8, key: []const u8 }{
        .{ .name = "bash", .verb = "Ran", .key = "command" },
        .{ .name = "bash_output", .verb = "Read output", .key = "id" },
        .{ .name = "bash_stop", .verb = "Stopped", .key = "id" },
        .{ .name = "read_file", .verb = "Read", .key = "path" },
        .{ .name = "write_file", .verb = "Wrote", .key = "path" },
        .{ .name = "edit_file", .verb = "Edited", .key = "path" },
        .{ .name = "use_skill", .verb = "Used skill", .key = "name" },
        .{ .name = "read_skill_file", .verb = "Read skill file", .key = "path" },
        .{ .name = "run_skill_script", .verb = "Ran skill script", .key = "script" },
    };
    for (verbs) |v| if (std.mem.eql(u8, call.name, v.name)) return .{ .verb = v.verb, .what = field(c, call.arguments, v.key) };
    return .{ .verb = call.name, .what = std.mem.trim(u8, call.arguments, " \n{}") };
}

/// A string or number field of a JSON object, read without parsing the
/// rest (the arguments of a long write stay unread).
fn field(c: *ui.Context, json: []const u8, key: []const u8) []const u8 {
    const quoted = c.print("\"{s}\"", .{key});
    const at = std.mem.indexOf(u8, json, quoted) orelse return "";
    var k = at + quoted.len;
    while (k < json.len and (json[k] == ' ' or json[k] == ':')) k += 1;
    if (k >= json.len) return "";
    if (json[k] != '"') {
        const stop = std.mem.indexOfAnyPos(u8, json, k, ",}") orelse json.len;
        return std.mem.trim(u8, json[k..stop], " \n");
    }
    var out: std.ArrayList(u8) = .empty;
    k += 1;
    while (k < json.len and json[k] != '"' and out.items.len < 240) : (k += 1) {
        var ch = json[k];
        if (ch == '\\' and k + 1 < json.len) {
            k += 1;
            ch = switch (json[k]) {
                'n', 't', 'r' => ' ',
                else => json[k],
            };
        }
        out.append(c.alloc(), ch) catch break;
    }
    return out.items;
}

fn row(c: *ui.Context, e: Entry) void {
    const status = e.status;
    const th = c.theme;
    const x = theme.extraOf(c);
    const open = &c.state(Disclosure, "tool-open").open;
    const col = ui.div(c).column().wFull();
    defer col.end();
    {
        const head = ui.div(c).row().wFull().h(28).px(6).gap(8).itemsCenter().rounded(7).hover(x.row_hover).control();
        defer head.end();
        // Each arrives as it is called.
        anim.enter(c, head, 4);
        {
            const mark = ui.div(c).size(14, 14).center();
            defer mark.end();
            switch (status) {
                .running => anim.spinner(c, 12, th.accent),
                .done => ui.icon(c, "checkmark", .{ .size = 11, .color = th.success }),
                .failed => ui.icon(c, "xmark", .{ .size = 11, .color = th.danger }),
                .skipped => ui.icon(c, "minus", .{ .size = 11, .color = x.faint }),
            }
        }
        const d = e;
        const hot = head.hovered() or open.*;
        ui.text(c, d.verb, .{ .size = 12.5, .weight = .medium, .color = if (status == .failed) th.danger else if (hot) th.text else th.text.alpha(0.82) });
        {
            const what = ui.div(c).column().grow().minW(0);
            defer what.end();
            if (d.what.len > 0) ui.text(c, d.what, .{ .size = 12, .family = theme.mono, .color = if (status == .running) th.muted else x.faint, .truncate = .ellipsis });
        }
        if (status == .running) {
            const l = ui.div(c);
            defer l.end();
            anim.breathe(c, l, 1.8, 0.45, 0);
            ui.text(c, "running", .{ .size = 11, .color = th.muted });
        } else if (status == .failed) ui.text(c, "failed", .{ .size = 11, .color = th.danger });
        anim.chevron(c, open.*, 9, if (hot) th.muted else x.faint);
        c.addA11y(head.index, .button, c.print("{s} {s}", .{ d.verb, d.what }), @tagName(status), open.*, true);
        if (head.clicked()) {
            open.* = !open.*;
            c.changed = true;
        }
    }
    const folded = anim.fold(c, "detail", open.*) orelse return;
    defer folded.end();
    const pad = ui.div(c).column().wFull().pl(28).pt(2).pb(6).gap(6);
    defer pad.end();
    if (e.input.len > 0) block(c, "INPUT", util.clip(e.input, 4000), false);
    if (e.output) |out| block(c, if (status == .failed) "ERROR" else "OUTPUT", util.clip(out, 8000), status == .failed);
    if (e.input.len == 0 and e.output == null) block(c, "OUTPUT", "Still running.", false);
}

/// A labelled block of monospaced text that scrolls by itself, its bar
/// along its own edge.
fn block(c: *ui.Context, label: []const u8, text: []const u8, failed: bool) void {
    const th = c.theme;
    const x = theme.extraOf(c);
    ui.key(c, label);
    const d = ui.div(c).column().wFull().maxH(240).scrollY().px(10).py(8).gap(4).rounded(8).bg(if (failed) th.danger.alpha(0.07) else x.code).border(if (failed) th.danger.alpha(0.25) else th.border);
    defer d.end();
    ui.text(c, label, .{ .size = 10, .weight = .semibold, .color = if (failed) th.danger else x.faint, .tracking = 0.6 });
    ui.text(c, if (text.len == 0) "(empty)" else text, .{ .size = 11.5, .family = theme.mono, .mono = true, .color = th.muted, .wrap = true });
}
