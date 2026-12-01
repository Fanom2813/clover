//! Whole turns with the coding tools, through the app, against a mock
//! provider: approvals, commands moved to the background, and stopping.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("nanoui").ui;
const theme = @import("ui/theme.zig");
const root_view = @import("ui/root.zig");
const App = @import("app.zig").App;
const mock = @import("testing/mock_server.zig");

const gpa = std.testing.allocator;
const io = std.testing.io;
const head = "Content-Type: text/event-stream\r\n";

fn call(comptime name: []const u8, comptime args: []const u8) mock.Reply {
    return .{ .headers = head, .body = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"" ++ name ++ "\",\"arguments\":\"" ++ args ++ "\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n" };
}

/// The prompt names the call to make; once its result is there, say so.
fn handle(_: []const u8, _: []const u8, body: []const u8) mock.Reply {
    if (std.mem.indexOf(u8, body, "\"role\":\"tool\"") == null) {
        if (std.mem.indexOf(u8, body, "DO-WRITE") != null) return call("write_file", "{\\\"path\\\":\\\"made.txt\\\",\\\"content\\\":\\\"hi\\\"}");
        if (std.mem.indexOf(u8, body, "DO-SLOW") != null) return call("bash", "{\\\"command\\\":\\\"echo started; sleep 600\\\"}");
        if (std.mem.indexOf(u8, body, "DO-RUN") != null) return call("bash", "{\\\"command\\\":\\\"echo from-shell; pwd\\\"}");
    }
    return .{ .headers = head, .body = "data: {\"choices\":[{\"delta\":{\"content\":\"done\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n" };
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    environ: std.process.Environ.Map,
    server: *mock.Server,
    app: *App,
    main: root_view.Main,
    path: [std.fs.max_path_bytes]u8 = undefined,
    dir: []const u8,

    fn init(f: *Fixture, mode: []const u8) !void {
        theme.registerFonts();
        f.tmp = std.testing.tmpDir(.{ .iterate = true });
        f.dir = f.path[0..try f.tmp.dir.realPath(io, &f.path)];
        f.server = try mock.Server.start(gpa, io, handle);
        var buf: [2048]u8 = undefined;
        try f.tmp.dir.writeFile(io, .{ .sub_path = "config.json", .data = try std.fmt.bufPrint(&buf, "{{\"custom\":[{{\"id\":\"custom-m\",\"name\":\"Mock\",\"base_url\":\"http://127.0.0.1:{d}/v1\",\"keyless\":true}}],\"providers\":[{{\"id\":\"custom-m\",\"model\":\"m\"}}],\"folder\":\"{s}\",\"mode\":\"{s}\"}}", .{ f.server.port, f.dir, mode }) });
        f.environ = .init(gpa);
        f.app = try App.create(gpa, io, &f.environ, f.dir);
        f.main = .{ .app = f.app };
    }

    fn deinit(f: *Fixture) void {
        f.main.deinit();
        f.app.destroy();
        f.server.stop(gpa);
        f.environ.deinit();
        f.tmp.cleanup();
    }

    fn send(f: *Fixture, text: []const u8) void {
        f.app.composer.set(text);
        f.app.send();
    }

    fn until(f: *Fixture, comptime ready: fn (*App) bool) !void {
        for (0..1000) |_| {
            _ = f.app.drain();
            if (ready(f.app)) return;
            try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        }
        return error.TimedOut;
    }

    fn result(f: *Fixture) []const u8 {
        for (f.app.conv.?.messages.items) |m| if (m.role == .tool) return m.content;
        return "";
    }
};

fn asked(a: *App) bool {
    return a.approval != null;
}
fn finished(a: *App) bool {
    return !a.engine.busy() and a.conv.?.messages.items.len == 4;
}
fn waiting(a: *App) bool {
    return a.engine.waiting_on.load(.acquire) != 0;
}
fn idle(a: *App) bool {
    return !a.engine.busy();
}

fn shot(f: *Fixture, name: []const u8) !void {
    const out = std.mem.span(std.c.getenv("CLOVER_SHOTS") orelse return);
    var t: ui.Tester = undefined;
    try t.init(gpa, .init(&f.main, root_view.Main.view), .{ .width = 720, .height = 600 });
    defer t.deinit();
    t.settle(1);
    t.advance(0.5);
    t.settle(2);
    var buf: [512]u8 = undefined;
    try t.screenshot(try std.fmt.bufPrint(&buf, "{s}/{s}.png", .{ out, name }));
}

test "supervised: a command waits for approval, then runs in the folder" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init("supervised");
    defer f.deinit();
    f.send("DO-RUN");
    try f.until(asked);
    try std.testing.expectEqualStrings("echo from-shell; pwd", f.app.approval.?.detail);
    try shot(&f, "approval");
    f.app.decide(.once);
    try f.until(finished);
    try std.testing.expect(std.mem.indexOf(u8, f.result(), "from-shell") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.result(), f.dir) != null);
    try std.testing.expect(std.mem.indexOf(u8, f.result(), "[exit code 0]") != null);
    // A command that was waited for is not kept.
    try std.testing.expectEqual(0, f.app.shells.count());
}

test "a declined change is not made; accepted edits need no asking" {
    {
        var f: Fixture = undefined;
        try f.init("supervised");
        defer f.deinit();
        f.send("DO-WRITE");
        try f.until(asked);
        f.app.decide(.deny);
        try f.until(finished);
        try std.testing.expectError(error.FileNotFound, f.tmp.dir.statFile(io, "made.txt", .{}));
        try std.testing.expectEqualStrings("The user did not allow this.", f.result());
    }
    var f: Fixture = undefined;
    try f.init("accept_edits");
    defer f.deinit();
    f.send("DO-WRITE");
    try f.until(finished);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("hi", try f.tmp.dir.readFile(io, "made.txt", &buf));
}

test "a running command is moved to the background and outlives the turn" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init("full_access");
    defer f.deinit();
    f.send("DO-SLOW");
    try f.until(waiting);
    const id = f.app.engine.waiting_on.load(.acquire);
    try shot(&f, "running");
    f.app.engine.to_background.store(true, .release);
    try f.until(finished);
    try std.testing.expect(std.mem.indexOf(u8, f.result(), "moved it to the background") != null);
    try std.testing.expect(!f.app.shells.wait(id, 0));
    try shot(&f, "background");
    try std.testing.expect(!f.app.shells.wait(id, 0));
    try std.testing.expect(f.app.shells.stop(id));
    try std.testing.expect(f.app.shells.wait(id, 5000));
}

test "stopping the turn stops the command it waits on" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init("full_access");
    defer f.deinit();
    f.send("DO-SLOW");
    try f.until(waiting);
    f.app.stop();
    try f.until(idle);
    try std.testing.expectEqual(0, f.app.shells.count());
    try std.testing.expect(std.mem.indexOf(u8, f.result(), "[the command was stopped]") != null);
}
