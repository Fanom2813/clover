//! The interface, driven without a window by nanoui's Tester: nothing
//! reaches the screen, the network or the user's files.
const std = @import("std");
const util = @import("core/util.zig");
const ui = @import("nanoui").ui;
const theme = @import("ui/theme.zig");
const root_view = @import("ui/root.zig");
const App = @import("app.zig").App;

const mock = @import("testing/mock_server.zig");
const gpa = std.testing.allocator;
const io = std.testing.io;

test {
    _ = @import("ui/markdown.zig");
    _ = @import("ui_tests_shell.zig");
    _ = @import("ui/usage_data.zig");
}

fn nothing(_: *u8, _: *ui.Context) void {}

test "each bundled Geist family is the one drawn" {
    theme.registerFonts();
    var unused: u8 = 0;
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&unused, nothing), .{});
    defer t.deinit();
    const sample = "Sphinx of black quartz, judge my vow 0123456789";
    const missing = t.text.width(sample, .{ .size = 40, .family = "No Such Family" });
    var widths: [4]f32 = undefined;
    for ([_][]const u8{ theme.sans, theme.mono, theme.serif, theme.pixel }, &widths, 0..) |family, *w, i| {
        w.* = t.text.width(sample, .{ .size = 40, .family = family });
        // nanoui's own text falls back to Geist itself, so there the sans
        // cannot be told from a missing family.
        if (i == 0 and ui.portable) continue;
        std.testing.expect(@abs(w.* - missing) > 0.5) catch |e| {
            std.debug.print("{s} fell back to the system font\n", .{family});
            return e;
        };
    }
    for (widths, 0..) |a, i| for (widths[i + 1 ..]) |b| try std.testing.expect(@abs(a - b) > 0.5);
}

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    environ: std.process.Environ.Map,
    app: *App,
    main: root_view.Main,
    path: [std.fs.max_path_bytes]u8 = undefined,

    pub fn init(f: *Fixture, config: []const u8) !void {
        theme.registerFonts();
        f.tmp = std.testing.tmpDir(.{ .iterate = true });
        const dir = f.path[0..try f.tmp.dir.realPath(io, &f.path)];
        try f.tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = config });
        f.environ = .init(gpa);
        f.app = try App.create(gpa, io, &f.environ, dir);
        f.main = .{ .app = f.app };
    }

    pub fn deinit(f: *Fixture) void {
        f.main.deinit();
        f.app.destroy();
        f.environ.deinit();
        f.tmp.cleanup();
    }

    pub fn tester(f: *Fixture, t: *ui.Tester) !void {
        try t.init(gpa, .init(&f.main, root_view.Main.view), .{ .width = 1160, .height = 760 });
        t.settle(1);
    }
};

test "with nothing connected the first screen leads to providers" {
    var f: Fixture = undefined;
    try f.init("{}");
    defer f.deinit();
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    try std.testing.expect(t.hasText("What should we work on?"));
    try t.clickText("Browse providers");
    t.settle(1);
    try std.testing.expectEqual(.providers, f.app.view);
    try t.clickText("Groq");
    t.settle(1);
    try std.testing.expect(t.hasText("https://api.groq.com/openai/v1"));
    try std.testing.expect(t.hasText("Paste your API key"));
}

test "a keyless provider connects, and sending without a server says why" {
    var f: Fixture = undefined;
    // An address nothing listens on, so no request leaves this machine.
    try f.init("{\"custom\":[{\"id\":\"custom-t\",\"name\":\"Nowhere\",\"base_url\":\"http://127.0.0.1:1/v1\",\"keyless\":true}],\"providers\":[{\"id\":\"custom-t\",\"model\":\"m\"}]}");
    defer f.deinit();
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    try std.testing.expect(t.hasText("What should we work on?") and !t.hasText("Browse providers"));
    f.app.engine.retry_base_ms = 1;
    f.app.composer.set("hello there");
    f.app.send();
    var waited: usize = 0;
    while (f.app.engine.busy() and waited < 1000) : (waited += 1) try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    t.advance(0.1);
    t.settle(1);
    try std.testing.expectEqual(1, f.app.chats.len);
    try std.testing.expectEqualStrings("hello there", f.app.chats[0].title);
    try std.testing.expect(std.mem.indexOf(u8, f.app.banner.items, "No provider could answer") != null);
    // The failed turn can be asked again, without repeating the prompt.
    try t.clickText("Retry");
    try std.testing.expect(f.app.engine.busy() or f.app.queue.items.items.len > 0);
    waited = 0;
    while (f.app.engine.busy() and waited < 1000) : (waited += 1) try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    t.advance(0.1);
    t.settle(1);
    try std.testing.expectEqual(1, f.app.conv.?.messages.items.len);
    try std.testing.expect(t.hasText("Retry"));
    f.app.deleteChat(f.app.chats[0].id);
    try std.testing.expectEqual(0, f.app.chats.len);
}

test "the command palette finds a screen, and settings has its own navigation" {
    var f: Fixture = undefined;
    try f.init("{}");
    defer f.deinit();
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    f.main.palette.show();
    t.advance(0.1);
    t.settle(1);
    t.typeText("usag");
    t.settle(1);
    t.key(.enter);
    t.settle(1);
    try std.testing.expectEqual(.usage, f.app.view);
    try std.testing.expect(!f.main.palette.open);
    try t.clickText("Skills");
    t.settle(1);
    try std.testing.expectEqual(.skills, f.app.view);
    try t.clickText("About Clover");
    t.settle(1);
    try std.testing.expectEqual(.about, f.app.view);
    try t.clickText("Back to chats");
    t.settle(1);
    try std.testing.expectEqual(.chat, f.app.view);
}

test "an agent is created through its form" {
    var f: Fixture = undefined;
    try f.init("{}");
    defer f.deinit();
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    f.app.view = .agents;
    t.advance(0.1);
    try std.testing.expect(t.hasText("No agents yet"));
    try t.clickText("New agent");
    t.settle(1);
    // Saved without a name: the dialog stays, and says why.
    try t.clickText("Create agent");
    t.settle(1);
    try std.testing.expect(f.main.forms.agent_open and t.hasText("Give the agent a short name."));
    f.app.banner.clearRetainingCapacity();
    t.settle(1);
    f.main.forms.agent_name.set("Reviewer");
    f.main.forms.agent_prompt.set("Review code.");
    try t.clickText("Create agent");
    t.settle(1);
    try std.testing.expect(!f.main.forms.agent_open);
    try std.testing.expectEqualStrings("Reviewer", f.app.cfg.value.agents[0].name);
    try std.testing.expect(t.hasText("Review code."));
}

test "every screen draws, in both appearances" {
    for ([_][]const u8{ "{\"appearance\":\"dark\"}", "{\"appearance\":\"light\"}" }) |config| {
        var f: Fixture = undefined;
        try f.init(config);
        defer f.deinit();
        var t: ui.Tester = undefined;
        try f.tester(&t);
        defer t.deinit();
        for (std.enums.values(@import("app.zig").View)) |view| {
            f.app.view = view;
            t.advance(0.1);
            t.settle(1);
        }
        f.app.sidebar_open = false;
        t.resize(720, 480);
        t.settle(1);
        // The tray's compact chat shares the state.
        var small: ui.Tester = undefined;
        try small.init(gpa, .init(&f.main, root_view.Main.compact), .{ .width = 380, .height = 520 });
        defer small.deinit();
        try std.testing.expect(small.hasText("Ask anything"));
    }
}

// `CLOVER_SHOTS=dir zig build test -Dportable=true` writes pictures of the
// screens, for looking at them.
test "screenshots when asked" {
    const out = std.mem.span(std.c.getenv("CLOVER_SHOTS") orelse return);
    var f: Fixture = undefined;
    try f.init("{\"providers\":[{\"id\":\"ollama\"},{\"id\":\"cli-claude\"},{\"id\":\"groq\"}]}");
    defer f.deinit();
    try f.app.ledger.record(.{ .provider = "groq", .model = "openai/gpt-oss-120b", .tokens_in = 5200, .tokens_out = 900 });
    try f.app.ledger.setPlan("cli-claude", .{ .session_used = 30, .session_reset = 4000000000, .week_used = 44, .week_reset = 4000000000 });
    try base_usage(&f);
    f.app.programs.set(.claude, "/usr/local/bin/claude");
    try f.tmp.dir.createDirPath(io, "chats");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "chats/demo.jsonl", .data = demo });
    f.app.reloadChats();
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    const S = struct {
        fn shot(tester: *ui.Tester, dir: []const u8, name: []const u8) !void {
            tester.advance(0.1);
            tester.settle(2);
            var buf: [512]u8 = undefined;
            try tester.screenshot(try std.fmt.bufPrint(&buf, "{s}/{s}.png", .{ dir, name }));
        }
    };
    try S.shot(&t, out, "empty");
    f.main.palette.show();
    try S.shot(&t, out, "palette");
    f.main.palette.open = false;
    f.app.openChat("demo");
    try S.shot(&t, out, "chat");
    f.app.view = .providers;
    f.main.forms.select("openrouter");
    try S.shot(&t, out, "providers");
    for ([_]@import("app.zig").View{ .usage, .mcp, .skills, .agents, .settings, .voice, .about }) |view| {
        f.app.view = view;
        try S.shot(&t, out, @tagName(view));
    }
    f.app.view = .usage;
    t.settle(1);
    // The first reset is Groq's; its row opens Groq's page.
    try t.clickText("in 50 min");
    try S.shot(&t, out, "usage-groq");
    f.main.usage.open_len = 0;
    f.app.view = .providers;
    f.main.forms.select("groq");
    try S.shot(&t, out, "p-groq");
    f.main.forms.select("cli-claude");
    try S.shot(&t, out, "p-claude");
    var tall: ui.Tester = undefined;
    try tall.init(gpa, .init(&f.main, root_view.Main.view), .{ .width = 1160, .height = 1600, .dark = true });
    defer tall.deinit();
    f.app.view = .usage;
    try S.shot(&tall, out, "tall");
    // The forms open over their pages.
    f.app.view = .mcp;
    f.main.forms.mcp_open = true;
    try S.shot(&t, out, "dialog-mcp");
    f.main.forms.mcp_open = false;
    f.app.view = .agents;
    f.main.forms.agent_open = true;
    try S.shot(&t, out, "dialog-agent");
    f.main.forms.agent_open = false;
    // A chat that used tools, one of which failed.
    try f.tmp.dir.writeFile(io, .{ .sub_path = "chats/tools.jsonl", .data = tool_demo });
    f.app.reloadChats();
    f.app.view = .chat;
    f.app.openChat("tools");
    try S.shot(&t, out, "tools");
    // The phone-sized window: no sidebar, then the sidebar over the chat.
    var phone: ui.Tester = undefined;
    try phone.init(gpa, .init(&f.main, root_view.Main.view), .{ .width = 390, .height = 760, .dark = true });
    defer phone.deinit();
    f.app.openChat("demo");
    try S.shot(&phone, out, "phone");
    f.app.openChat("tools");
    f.app.composer.set("Can the queue survive a crash too?");
    try S.shot(&phone, out, "phone-tools");
    f.app.composer.set("");
    _ = phone.shortcut(.{ .key = 'b', .cmd = @import("builtin").os.tag == .macos, .ctrl = @import("builtin").os.tag != .macos });
    try S.shot(&phone, out, "phone-drawer");
    f.main.drawer = false;
    f.app.view = .settings;
    try S.shot(&phone, out, "phone-settings");
    f.app.view = .providers;
    try S.shot(&phone, out, "phone-providers");
    f.app.view = .chat;
    var small: ui.Tester = undefined;
    try small.init(gpa, .init(&f.main, root_view.Main.compact), .{ .width = 380, .height = 520, .dark = true });
    defer small.deinit();
    f.app.view = .chat;
    try S.shot(&small, out, "compact");
}

const demo =
    \\{"title":"Sync offline edits on reconnect","created":1796000000}
    \\{"role":"user","content":"Notes typed offline are lost on reload. Queue edits locally and sync them when we reconnect."}
    \\{"role":"assistant","content":"Offline edits now survive a reload.\n\n- **Queue first.** Every edit is written locally, in `queue.ts`.\n- **Replay in order.** The queue drains oldest first.\n\n## Checks\n\n| Check | Result |\n|---|---|\n| Unit tests | 14 passed |\n| Typecheck | Clean |\n\n```ts\nexport function drain(q: Edit[]) {\n  while (q.length) send(q.shift()!);\n}\n```","provider":"Groq","model":"openai/gpt-oss-120b","tokens_in":812,"tokens_out":164}
    \\
;

pub const tool_demo =
    \\{"title":"Make the queue durable","created":1796000000}
    \\{"role":"user","content":"Find where edits are queued and make the queue survive a crash."}
    \\{"role":"assistant","content":"","reasoning":"The queue lives in queue.ts. I should read it, then check the tests.","calls":[{"id":"a","name":"read_file","arguments":"{\"path\":\"src/queue.ts\"}"},{"id":"b","name":"bash","arguments":"{\"command\":\"npm test -- queue\"}"}],"provider":"Groq","model":"openai/gpt-oss-120b"}
    \\{"role":"tool","call_id":"a","name":"read_file","content":"export const queue: Edit[] = [];"}
    \\{"role":"tool","call_id":"b","name":"bash","content":"Error: jest not found","is_error":true}
    \\{"role":"assistant","content":"The queue was in memory only, so a crash lost it. It is now written to **IndexedDB** before each edit is applied.","provider":"Groq","model":"openai/gpt-oss-120b","tokens_in":1200,"tokens_out":90}
    \\
;

test "answers far out of view are not built, and come back when scrolled to" {
    var f: Fixture = undefined;
    try f.init("{\"providers\":[{\"id\":\"ollama\"}]}");
    defer f.deinit();
    const history = @import("core/history.zig");
    {
        var c = try history.Conversation.create(gpa, f.app.root, "far", "Far");
        defer c.deinit();
        try c.add(f.app.root, .{ .role = .assistant, .content = "FIRSTANSWER", .provider = "Groq", .model = "m" });
        for (0..30) |_| try c.add(f.app.root, .{ .role = .assistant, .content = "one\n\ntwo\n\nthree\n\nfour\n\nfive", .provider = "Groq", .model = "m" });
        try c.add(f.app.root, .{ .role = .assistant, .content = "LASTANSWER", .provider = "Groq", .model = "m" });
    }
    f.app.openChat("far");
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    for (0..3) |_| t.frame();
    // The chat follows its end; the first answer is far above.
    try std.testing.expect(t.hasText("LASTANSWER"));
    try std.testing.expect(!t.hasText("FIRSTANSWER"));
    const at_end = t.findText("LASTANSWER").?;
    for (0..3) |_| t.frame();
    try std.testing.expectEqual(at_end.y, t.findText("LASTANSWER").?.y);
    for (0..40) |_| {
        t.scroll(700, 300, 600);
        t.frame();
    }
    if (!t.hasText("FIRSTANSWER")) for (0..80) |_| {
        t.scroll(700, 300, -600);
        t.frame();
        if (t.hasText("FIRSTANSWER")) break;
    };
    try std.testing.expect(t.hasText("FIRSTANSWER"));
}

test "hovering moves nothing" {
    var f: Fixture = undefined;
    try f.init("{\"providers\":[{\"id\":\"ollama\"}]}");
    defer f.deinit();
    const history = @import("core/history.zig");
    {
        var c = try history.Conversation.create(gpa, f.app.root, "h", "A chat with a title long enough to be cut short by the sidebar");
        defer c.deinit();
        try c.add(f.app.root, .{ .role = .assistant, .content = "ANSWER", .provider = "Groq", .model = "m" });
    }
    f.app.reloadChats();
    f.app.openChat("h");
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    var moved: usize = 0;
    inline for (.{ .chat, .providers, .usage, .mcp, .skills, .agents, .settings }) |screen| {
        f.app.view = screen;
        t.settle(1);
        // Over each piece of text on the screen: rows, buttons and labels.
        var points: std.ArrayList([2]f32) = .empty;
        defer points.deinit(gpa);
        for (t.ctx.nodes.items) |n| {
            if (n.content != .text or n.rect.y < 0 or n.rect.y > 750 or points.items.len == 40) continue;
            try points.append(gpa, .{ n.rect.x + @min(n.rect.w / 2, 40), n.rect.y + n.rect.h / 2 });
        }
        for (points.items) |at| {
            t.moveTo(1159, 759);
            t.settle(0.3);
            var before: std.ArrayList([2]f32) = .empty;
            defer before.deinit(gpa);
            for (t.ctx.nodes.items) |n| if (n.content == .text) try before.append(gpa, .{ n.rect.x, n.rect.y });
            t.moveTo(at[0], at[1]);
            t.frame();
            // Every text that was there is still where it was (a hover may add some, such as a tooltip).
            for (before.items) |b| {
                for (t.ctx.nodes.items) |n| {
                    if (n.content == .text and n.rect.x == b[0] and n.rect.y == b[1]) break;
                } else {
                    if (moved < 8) std.debug.print("moved on {s}: pointer {d},{d} text was at {d},{d}\n", .{ @tagName(screen), at[0], at[1], b[0], b[1] });
                    moved += 1;
                    break;
                }
            }
        }
    }
    try std.testing.expectEqual(0, moved);
}

test "motion settles, and a settled screen asks for no more frames" {
    var f: Fixture = undefined;
    try f.init("{\"providers\":[{\"id\":\"ollama\"}]}");
    defer f.deinit();
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    f.main.palette.show();
    t.frame();
    t.frame();
    try std.testing.expect(t.ctx.animating);
    t.settle(2);
    try std.testing.expect(!t.ctx.animating);
    f.main.palette.open = false;
    f.app.view = .settings;
    t.frame();
    t.frame();
    try std.testing.expect(t.ctx.animating);
    t.settle(2);
    try std.testing.expect(!t.ctx.animating);
}

test "the sidebar and a reasoning section ease, then settle" {
    var f: Fixture = undefined;
    try f.init("{\"providers\":[{\"id\":\"ollama\"}]}");
    defer f.deinit();
    const history = @import("core/history.zig");
    {
        var c = try history.Conversation.create(gpa, f.app.root, "r", "Thinking");
        defer c.deinit();
        try c.add(f.app.root, .{ .role = .assistant, .content = "ANSWER", .reasoning = "BECAUSE", .provider = "Groq", .model = "m" });
    }
    f.app.reloadChats();
    f.app.openChat("r");
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    t.settle(2);

    const closed = t.findText("ANSWER").?.y;
    const head = t.findText("Reasoning").?;
    t.click(head.x + 4, head.y + head.h / 2);
    for (0..4) |_| t.frame();
    const midway = t.findText("ANSWER").?.y;
    t.settle(2);
    const opened = t.findText("ANSWER").?.y;
    try std.testing.expect(closed < midway and midway < opened);
    try std.testing.expect(t.hasText("BECAUSE"));

    const wide = t.findText("ANSWER").?.x;
    f.app.sidebar_open = false;
    for (0..5) |_| t.frame();
    const sliding = t.findText("ANSWER").?.x;
    t.settle(2);
    const gone = t.findText("ANSWER").?.x;
    try std.testing.expect(wide > sliding and sliding > gone);
    try std.testing.expect(!t.hasText("CLOVER"));
    try std.testing.expect(!t.ctx.animating);
}

test "drafts stay with their chat, arrows recall, and slash offers skills" {
    var f: Fixture = undefined;
    try f.init("{\"providers\":[{\"id\":\"ollama\"}]}");
    defer f.deinit();
    const history = @import("core/history.zig");
    inline for (.{ "one", "two" }) |id| {
        var c = try history.Conversation.create(gpa, f.app.root, id, id);
        defer c.deinit();
        try c.add(f.app.root, .{ .role = .user, .content = id ++ " first" });
        try c.add(f.app.root, .{ .role = .user, .content = id ++ " second" });
    }
    try f.app.root.write("skills/tidy/SKILL.md", "---\nname: tidy\ndescription: Tidy up.\n---\nBe tidy.\n");
    f.app.reloadSkills();
    f.app.reloadChats();
    f.app.openChat("one");
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();

    f.app.composer.set("half typed");
    f.app.openChat("two");
    try std.testing.expectEqualStrings("", f.app.composer.text());
    f.app.openChat("one");
    try std.testing.expectEqualStrings("half typed", f.app.composer.text());

    f.app.composer.set("");
    f.app.composer.focus();
    t.settle(1);
    t.key(.up);
    try std.testing.expectEqualStrings("one second", f.app.composer.text());
    t.key(.up);
    try std.testing.expectEqualStrings("one first", f.app.composer.text());
    t.key(.down);
    t.key(.down);
    try std.testing.expectEqualStrings("", f.app.composer.text());

    t.typeText("/ti");
    t.settle(1);
    try std.testing.expect(t.hasText("/tidy"));
    t.key(.enter);
    try std.testing.expectEqualStrings("/tidy ", f.app.composer.text());
}

fn answerOk(_: []const u8, _: []const u8, _: []const u8) mock.Reply {
    return .{ .headers = "Content-Type: text/event-stream\r\n", .body = "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n" };
}

test "a prompt sent while answering is queued, then sent" {
    const server = try mock.Server.start(gpa, io, answerOk);
    defer server.stop(gpa);
    var buf: [256]u8 = undefined;
    var f: Fixture = undefined;
    try f.init(try std.fmt.bufPrint(&buf, "{{\"custom\":[{{\"id\":\"custom-m\",\"name\":\"Mock\",\"base_url\":\"http://127.0.0.1:{d}/v1\",\"keyless\":true}}],\"providers\":[{{\"id\":\"custom-m\",\"model\":\"m\"}}]}}", .{server.port}));
    defer f.deinit();

    f.app.composer.set("first");
    f.app.send();
    // The turn counts as running until its events are taken, below.
    f.app.composer.set("second");
    if (!f.app.engine.busy()) return error.SkipZigTest;
    f.app.send();
    try std.testing.expectEqualStrings("second", f.app.queued.items);
    try std.testing.expectEqualStrings("", f.app.composer.text());

    var waited: usize = 0;
    while (waited < 500) : (waited += 1) {
        _ = f.app.drain();
        if (!f.app.engine.busy() and f.app.conv.?.messages.items.len == 4) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    const messages = f.app.conv.?.messages.items;
    try std.testing.expectEqual(4, messages.len);
    try std.testing.expectEqualStrings("second", messages[2].content);
    try std.testing.expectEqualStrings("ok", messages[3].content);
    try std.testing.expectEqual(0, f.app.queued.items.len);
}

test "a dropped file is attached, sent with the prompt and kept" {
    var f: Fixture = undefined;
    try f.init("{\"providers\":[{\"id\":\"ollama\"}]}");
    defer f.deinit();
    try f.app.root.write("note.txt", "remember this");
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    var buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "file://{s}/note.txt", .{f.app.root.path});
    const at = t.findText("Ask anything. Type / for skills").?;
    t.drop(at.x + 4, at.y + 4, &.{url}, "");
    t.settle(1);
    try std.testing.expectEqual(1, f.app.attached.items.len);
    try std.testing.expect(t.hasText("note.txt"));
    // Nothing listens for Ollama here; the prompt is saved all the same.
    f.app.send();
    try std.testing.expectEqual(0, f.app.attached.items.len);
    try std.testing.expectEqualStrings("note.txt", f.app.chats[0].title);
    try std.testing.expectEqualStrings("remember this", f.app.conv.?.messages.items[0].files[0].data);
    f.app.stop();
}

test "voice input is off until chosen, and settings offers the models" {
    var f: Fixture = undefined;
    try f.init("{\"providers\":[{\"id\":\"ollama\"}]}");
    defer f.deinit();
    try std.testing.expectEqualStrings("", f.app.cfg.value.speech_model);
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&f.main, root_view.Main.view), .{ .width = 1160, .height = 1400 });
    defer t.deinit();
    t.settle(1);
    f.app.view = .voice;
    t.settle(1);
    if (@import("speech/catalog.zig").engine == null) return;
    try std.testing.expect(t.hasText("Downloaded models"));
    try std.testing.expect(t.hasText("English") and t.hasText("Other languages"));
    try std.testing.expect(t.hasText("Speech recognition") and t.hasText("With your API key"));
    // Engine and model together, before anything is on disk.
    try std.testing.expect(t.hasText("40 MB to download"));
    if (std.c.getenv("CLOVER_SHOTS")) |dir| {
        var buf: [512]u8 = undefined;
        try t.screenshot(try std.fmt.bufPrint(&buf, "{s}/voice.png", .{std.mem.span(dir)}));
    }
}

// `CLOVER_BENCH=1 zig build test -Doptimize=fast -Dshots=true` prints the
// numbers recorded in docs/performance.md.
test "benchmarks when asked" {
    if (std.c.getenv("CLOVER_BENCH") == null) return error.SkipZigTest;
    const history = @import("core/history.zig");
    const openai = @import("providers/openai.zig");
    const catalog = @import("catalog/catalog.zig");
    var f: Fixture = undefined;
    try f.init("{\"providers\":[{\"id\":\"ollama\"}]}");
    defer f.deinit();
    const answer = "Here is **the plan**:\n\n- one step with `code`\n- another step, a little longer than the first one\n\n```zig\nconst x = 1;\n```\n";
    {
        var c = try history.Conversation.create(gpa, f.app.root, "bench", "Long chat");
        defer c.deinit();
        for (0..1000) |_| {
            try c.add(f.app.root, .{ .role = .user, .content = "What should we do next about the failing build?" });
            try c.add(f.app.root, .{ .role = .assistant, .content = answer, .provider = "Groq", .model = "m" });
        }
    }
    const now = struct {
        fn us() f64 {
            return @as(f64, @floatFromInt(std.Io.Timestamp.now(io, .awake).nanoseconds)) / 1000;
        }
    };
    var start = now.us();
    f.app.openChat("bench");
    std.debug.print("\nload 2000 messages: {d:.1} ms, {d} KiB held\n", .{ (now.us() - start) / 1000, f.app.conv.?.arena.queryCapacity() / 1024 });

    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    start = now.us();
    for (0..200) |_| {
        t.ctx.changed = true;
        t.frame();
    }
    std.debug.print("frame of that chat, rebuilt whole (build, layout, paint): {d:.2} ms, {d} boxes\n", .{ (now.us() - start) / 200 / 1000, t.ctx.nodes.items.len });
    // An answer streaming in under it: a few words more each frame. The
    // engine is marked busy on this chat so the live answer is drawn.
    @memcpy(f.app.live_id[0.."bench".len], "bench");
    f.app.live_len = "bench".len;
    f.app.engine.running.store(true, .release);
    defer f.app.engine.running.store(false, .release);
    f.app.stream.started_ms = util.nowMs(io);
    try f.app.stream.provider.appendSlice(gpa, "Groq");
    start = now.us();
    for (0..200) |_| {
        // About 150 bytes a frame: a 30 KiB answer by the end.
        try f.app.stream.content.appendSlice(gpa, "More words arrive with **some bold**, a `code span`, and a list:\n\n- one item that runs on a little\n- another\n\nThen a paragraph again. ");
        t.ctx.changed = true;
        t.frame();
    }
    std.debug.print("frame while an answer streams in ({d} KiB of it by the end): {d:.2} ms\n", .{ f.app.stream.content.items.len / 1024, (now.us() - start) / 200 / 1000 });
    f.app.stream.content.clearRetainingCapacity();
    var ru: std.c.rusage = undefined;
    _ = std.c.getrusage(0, &ru);
    std.debug.print("peak memory of the whole test process: {d:.1} MiB\n", .{@as(f64, @floatFromInt(ru.maxrss)) / (1024 * 1024)});

    var a: openai.Answer = .init(gpa);
    defer a.deinit();
    const chunk = "{\"id\":\"x\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"word \"},\"finish_reason\":null}]}";
    start = now.us();
    for (0..100_000) |_| _ = try a.event(chunk);
    std.debug.print("stream parse: {d:.2} us per chunk; 100k chunks hold {d} KiB for {d} KiB of text, scratch {d} KiB\n", .{ (now.us() - start) / 100_000, a.retainedBytes() / 1024, a.content.items.len / 1024, a.scratch.queryCapacity() / 1024 });

    start = now.us();
    var matched: usize = 0;
    for (0..1000) |_| for (catalog.builtin_providers) |p| {
        if (std.ascii.findIgnoreCase(p.name, "router") != null) matched += 1;
    };
    std.debug.print("search {d} providers: {d:.1} us ({d} hits)\n", .{ catalog.builtin_providers.len, (now.us() - start) / 1000, matched / 1000 });
}

/// A month of made-up use across three providers, for pictures and tests.
pub fn base_usage(f: *Fixture) !void {
    const usage = @import("core/usage.zig");
    const now = util.nowSec(f.app.io);
    const today = usage.dayOf(now);
    const a = f.app.ledger.arena.allocator();
    for (1..30) |k| {
        const d = today - @as(i32, @intCast(k));
        const n: u64 = 8 + (k * 7) % 23;
        try f.app.ledger.rows.append(f.app.gpa, .{ .day = d, .provider = try a.dupe(u8, "groq"), .model = try a.dupe(u8, if (k % 3 == 0) "llama-3.3-70b-versatile" else "openai/gpt-oss-120b"), .requests = n, .errors = k % 9 / 8, .tokens_in = n * 1400, .tokens_out = n * 300 });
        if (k % 2 == 0) try f.app.ledger.rows.append(f.app.gpa, .{ .day = d, .provider = try a.dupe(u8, "cli-claude"), .model = try a.dupe(u8, "sonnet"), .requests = 3 + k % 5, .est_in = 9000, .est_out = 2000 });
    }
    try f.app.ledger.setQuota(.{ .provider = "groq", .requests_limit = 1000, .requests_left = 742, .requests_reset = now + 3 * 3600 + 600, .tokens_limit = 200000, .tokens_left = 61000, .tokens_reset = now + 3030 });
}
