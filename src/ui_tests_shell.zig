//! The shell at rest: the phone-width window, its drawer, the work log and
//! the new screens settle without asking for frames.
const std = @import("std");
const ui = @import("nanoui").ui;
const root_view = @import("ui/root.zig");
const base = @import("ui_tests.zig");
const Fixture = base.Fixture;
const tool_demo = base.tool_demo;
const gpa = std.testing.allocator;
const io = std.testing.io;

test "every new screen and the phone drawer come to rest" {
    var f: Fixture = undefined;
    try f.init("{\"providers\":[{\"id\":\"ollama\"}]}");
    defer f.deinit();
    try f.tmp.dir.createDirPath(io, "chats");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "chats/tools.jsonl", .data = tool_demo });
    f.app.reloadChats();
    f.app.openChat("tools");
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&f.main, root_view.Main.view), .{ .width = 390, .height = 760 });
    defer t.deinit();
    const rest = struct {
        fn check(tester: *ui.Tester) !void {
            tester.moveTo(1, 700);
            tester.settle(3);
            try std.testing.expect(!tester.ctx.animating);
            // Only a focused field's blinking caret may ask for frames.
            if (!tester.ctx.focus_is_text) try std.testing.expect(tester.ctx.frame_in == null);
            // Nothing the GPU keeps turning either (spinners, breathing).
            try std.testing.expect(tester.ctx.time_driven == .none);
        }
    };
    // Phone width: the chat fills it, with no sidebar.
    try rest.check(&t);
    try std.testing.expect(!t.hasText("Search chats"));
    // ⌘B slides the drawer over; it closes once something is chosen.
    const mac = @import("builtin").os.tag == .macos;
    _ = t.shortcut(.{ .key = 'b', .cmd = mac, .ctrl = !mac });
    try rest.check(&t);
    try std.testing.expect(f.main.drawer and t.hasText("Search chats"));
    // New chat is the icon at the end of the drawer's head, level with the name.
    const name = t.findText("CLOVER").?;
    t.click(@import("ui/sidebar.zig").width - 8 - 14, name.y + name.h / 2);
    try rest.check(&t);
    try std.testing.expect(!f.main.drawer and f.app.conv == null);
    f.app.openChat("tools");
    t.settle(1);
    // A tool row opens onto its error.
    try t.clickText("npm test -- queue");
    try rest.check(&t);
    try std.testing.expect(t.hasText("Error: jest not found"));
    inline for (.{ .settings, .voice, .about }) |screen| {
        f.app.view = screen;
        try rest.check(&t);
    }
}

test "every appearance draws in Clover's fonts" {
    // nanoui sets the frame's fonts from the theme the view chooses; a null
    // choice ("System") would fall back to its own, fontless themes.
    for ([_][]const u8{ "dark", "light", "system" }) |look| {
        var f: Fixture = undefined;
        var buf: [64]u8 = undefined;
        try f.init(try std.fmt.bufPrint(&buf, "{{\"appearance\":\"{s}\"}}", .{look}));
        defer f.deinit();
        var t: ui.Tester = undefined;
        try t.init(gpa, .init(&f.main, root_view.Main.view), .{ .width = 800, .height = 600 });
        defer t.deinit();
        t.settle(1);
        const chosen = t.ctx.theme_chosen orelse return error.NoThemeChosen;
        try std.testing.expectEqualStrings("Geist", chosen.font.?);
        try std.testing.expectEqualStrings("Geist Mono", chosen.mono_font.?);
        try std.testing.expectEqualStrings("Geist", t.ctx.theme.font.?);
    }
}

test "settings choices are dropdowns" {
    var f: Fixture = undefined;
    try f.init("{\"appearance\":\"dark\"}");
    defer f.deinit();
    f.app.view = .settings;
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&f.main, root_view.Main.view), .{ .width = 1160, .height = 760 });
    defer t.deinit();
    t.settle(1);
    // The closed button shows only the choice; the list opens on a click.
    try std.testing.expect(!t.hasText("Light"));
    try t.clickText("Dark");
    t.settle(1);
    if (std.c.getenv("CLOVER_SHOTS")) |dir| try t.screenshot(t.ctx.print("{s}/settings-select.png", .{std.mem.span(dir)}));
    try t.clickText("Light");
    t.settle(1);
    try std.testing.expectEqual(.light, f.app.cfg.value.appearance);
    try std.testing.expect(!t.hasText("System"));
}

test "usage is an overview that opens each provider's page" {
    var f: Fixture = undefined;
    try f.init("{\"appearance\":\"dark\",\"providers\":[{\"id\":\"groq\"},{\"id\":\"cli-claude\"}]}");
    defer f.deinit();
    try base.base_usage(&f);
    try f.app.ledger.setPlan("cli-claude", .{ .session_used = 30, .session_reset = 4000000000 });
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    f.app.view = .usage;
    t.settle(1);
    // The overview: figures, a chart, what resets next, one row a provider.
    try std.testing.expect(t.hasText("Requests by day"));
    try std.testing.expect(t.hasText("Next resets"));
    try std.testing.expect(t.hasText("Tokens") and t.hasText("Top models"));
    // Groq's token window, reported to reset in 50 minutes, comes first.
    try std.testing.expect(t.hasText("in 50 min"));
    // A bar's tooltip, drawn after the view has returned, reads its own
    // copy of the day's figures (it once read a dead local and crashed).
    const today = t.findText("Today").?;
    t.moveTo(today.x + today.w - 4, today.y - 30);
    t.advance(0.8);
    try std.testing.expect(t.tooltipText() != null);
    try std.testing.expect(t.hasText("Nothing sent"));
    t.moveTo(1, 700);
    t.settle(0.5);
    // A reset opens its provider's page.
    try t.clickText("in 50 min");
    t.settle(1);
    try std.testing.expect(t.hasText("Limits") and f.main.usage.opened() != null);
    try std.testing.expect(t.hasText("742 left of 1.0k"));
    try std.testing.expect(t.hasText("Reported") and t.hasText("Listed"));
    try std.testing.expect(t.hasText("llama-3.3-70b-versatile"));
    // The same on a provider's page, where it crashed: a day with use.
    const last = t.findText("Today").?;
    t.moveTo(last.x - 40, last.y - 20);
    t.advance(0.8);
    try std.testing.expect(t.tooltipText() != null);
    try std.testing.expect(t.hasText("openai/gpt-oss-120b") or t.hasText("llama-3.3-70b-versatile"));
    t.moveTo(1, 700);
    t.settle(0.5);
    // Back to every provider.
    const back = t.findText("Groq").?;
    t.click(back.x - 20, back.y + back.h / 2);
    t.settle(1);
    try std.testing.expect(t.hasText("Next resets"));
}

test "an installed agent's commands show in the work log, with their output" {
    var f: Fixture = undefined;
    try f.init("{\"appearance\":\"dark\"}");
    defer f.deinit();
    const history = @import("core/history.zig");
    {
        var c = try history.Conversation.create(gpa, f.app.root, "agent", "An agent at work");
        defer c.deinit();
        try c.add(f.app.root, .{ .role = .user, .content = "Run the tests" });
        try c.add(f.app.root, .{ .role = .assistant, .content = "Both pass.", .reasoning = "Check first.", .provider = "Codex (installed)", .model = "default", .steps = &.{
            .{ .id = "c1", .verb = "Ran", .what = "zig build test", .output = "All 12 tests passed.", .done = true },
            .{ .id = "c2", .verb = "Ran", .what = "false", .output = "exit code 1", .done = true, .failed = true },
        } });
    }
    f.app.reloadChats();
    f.app.openChat("agent");
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    t.settle(1);
    try std.testing.expect(t.hasText("Reasoning") and t.hasText("zig build test") and t.hasText("failed"));
    try std.testing.expect(!t.hasText("All 12 tests passed."));
    try t.clickText("zig build test");
    t.settle(1);
    try std.testing.expect(t.hasText("All 12 tests passed."));
}

test "every screen at rest asks for no frames, at desktop and phone widths" {
    var f: Fixture = undefined;
    try f.init("{\"providers\":[{\"id\":\"groq\"},{\"id\":\"ollama\"}]}");
    defer f.deinit();
    // Use, but no limit that resets at a moment: nothing on screen counts down.
    try f.app.ledger.record(.{ .provider = "ollama", .model = "m", .tokens_in = 10, .tokens_out = 5 });
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    for ([_]f32{ 1160, 390 }) |w| {
        t.resize(w, 760);
        for ([_]@import("app.zig").View{ .chat, .providers, .usage, .mcp, .skills, .agents, .settings, .voice, .about }) |view| {
            f.app.view = view;
            t.moveTo(1, 700);
            t.settle(3);
            if (t.ctx.animating or t.ctx.frame_in != null) std.debug.print("{s} at {d}: still asking for frames\n", .{ @tagName(view), w });
            try std.testing.expect(!t.ctx.animating);
            try std.testing.expect(t.ctx.frame_in == null);
            try std.testing.expect(t.ctx.time_driven == .none);
        }
    }
    // A provider's page too, opened from Usage.
    f.main.usage.openProvider("ollama");
    f.app.view = .usage;
    t.settle(3);
    try std.testing.expect(t.ctx.frame_in == null and !t.ctx.animating);
}

test "the working spinner is made of shapes the GPU turns" {
    var f: Fixture = undefined;
    try f.init("{\"providers\":[{\"id\":\"ollama\"}]}");
    defer f.deinit();
    try f.tmp.dir.createDirPath(io, "chats");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "chats/tools.jsonl", .data = tool_demo });
    f.app.reloadChats();
    f.app.openChat("tools");
    // A turn in progress on this chat, so the working row shows.
    @memcpy(f.app.live_id[0.."tools".len], "tools");
    f.app.live_len = "tools".len;
    f.app.engine.running.store(true, .release);
    defer f.app.engine.running.store(false, .release);
    try f.app.stream.provider.appendSlice(gpa, "Groq");
    var t: ui.Tester = undefined;
    try f.tester(&t);
    defer t.deinit();
    t.settle(1);
    try std.testing.expect(t.hasText("Working"));
    // nanoui's shader turns boxes and glyphs by `spin`; a canvas's lines
    // (kind 6) and triangles (kind 7) are drawn where they are, so a
    // spinner drawn with them stands still.
    var turning: usize = 0;
    for (t.instances.items) |inst| if (inst.xf[1] != 0) {
        try std.testing.expect(inst.kind != 6 and inst.kind != 7);
        turning += 1;
    };
    try std.testing.expect(turning >= 12);
    if (std.c.getenv("CLOVER_SHOTS")) |dir| {
        var buf: [512]u8 = undefined;
        try t.screenshot(try std.fmt.bufPrint(&buf, "{s}/working.png", .{std.mem.span(dir)}));
    }
}
