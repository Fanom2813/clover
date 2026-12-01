//! OpenRouter's OAuth PKCE sign-in: the browser asks the user, the answer
//! comes to a listener on this computer, and the code is traded for a key.
//! https://openrouter.ai/docs/guides/overview/auth/oauth
const std = @import("std");
const net = @import("net.zig");
const util = @import("util.zig");
const Io = std.Io;

const b64 = std.base64.url_safe_no_pad.Encoder;

pub const Flow = struct {
    io: Io,
    server: Io.net.Server,
    port: u16,
    verifier: [43]u8,
    state: [22]u8,
    cancelled: std.atomic.Value(bool) = .init(false),

    pub fn start(io: Io) !Flow {
        var random: [32 + 16]u8 = undefined;
        try io.randomSecure(&random);
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        const server = try address.listen(io, .{});
        var f: Flow = .{ .io = io, .server = server, .port = server.socket.address.getPort(), .verifier = undefined, .state = undefined };
        _ = b64.encode(&f.verifier, random[0..32]);
        _ = b64.encode(&f.state, random[32..]);
        return f;
    }

    pub fn deinit(f: *Flow) void {
        f.server.deinit(f.io);
    }

    pub fn url(f: *const Flow, gpa: std.mem.Allocator) ![]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&f.verifier, &digest, .{});
        var challenge: [43]u8 = undefined;
        _ = b64.encode(&challenge, &digest);
        return std.fmt.allocPrint(gpa, "https://openrouter.ai/auth?callback_url=http%3A%2F%2Flocalhost%3A{d}%2Fcallback&code_challenge={s}&code_challenge_method=S256&state={s}", .{ f.port, challenge, f.state });
    }

    /// Unblocks `wait` from another thread.
    pub fn cancel(f: *Flow) void {
        f.cancelled.store(true, .release);
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(f.port) };
        const s = address.connect(f.io, .{ .mode = .stream }) catch return;
        s.close(f.io);
    }

    /// Blocks until the browser comes back with a code for this flow.
    pub fn wait(f: *Flow, arena: std.mem.Allocator) ![]const u8 {
        while (true) {
            const stream = try f.server.accept(f.io);
            defer stream.close(f.io);
            if (f.cancelled.load(.acquire)) return error.Cancelled;
            var in: [4096]u8 = undefined;
            var reader = stream.reader(f.io, &in);
            const line = reader.interface.takeDelimiterExclusive('\n') catch continue;
            const found = callbackCode(line, &f.state);
            var out: [512]u8 = undefined;
            var writer = stream.writer(f.io, &out);
            const text = if (found != null) "Clover is signed in. You can close this tab." else "Not the sign-in Clover is waiting for.";
            writer.interface.print("HTTP/1.1 {s}\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ if (found != null) "200 OK" else "404 Not Found", text.len, text }) catch {};
            writer.interface.flush() catch {};
            if (found) |code| return arena.dupe(u8, code);
        }
    }

    /// Trades the code for an API key. The caller wipes it.
    pub fn exchange(f: *const Flow, gpa: std.mem.Allocator, code: []const u8) ![]u8 {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try util.toJson(a, .{ .code = code, .code_verifier = f.verifier[0..], .code_challenge_method = "S256" });
        const r = try net.fetch(a, .{ .method = "POST", .url = "https://openrouter.ai/api/v1/auth/keys", .headers = &.{.{ .name = "Content-Type", .value = "application/json" }}, .body = body }, 64 * 1024);
        if (r.status != 200) return error.ExchangeRefused;
        const v = try util.fromJson(struct { key: []const u8 }, a, r.body);
        return gpa.dupe(u8, v.key);
    }
};

/// The `code` of `GET /callback?...` whose `state` is ours.
fn callbackCode(request_line: []const u8, state: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, request_line, ' ');
    if (!std.mem.eql(u8, parts.next() orelse return null, "GET")) return null;
    const target = parts.next() orelse return null;
    if (!std.mem.startsWith(u8, target, "/callback?")) return null;
    var query = std.mem.splitScalar(u8, target["/callback?".len..], '&');
    var code: ?[]const u8 = null;
    var state_ok = false;
    while (query.next()) |pair| {
        if (std.mem.startsWith(u8, pair, "code=")) code = pair[5..];
        if (std.mem.startsWith(u8, pair, "state=")) state_ok = std.mem.eql(u8, pair[6..], state);
    }
    const c = code orelse return null;
    if (!state_ok or c.len == 0 or c.len > 512) return null;
    return c;
}

test "only a callback with our state yields its code" {
    try std.testing.expectEqualStrings("abc", callbackCode("GET /callback?code=abc&state=s HTTP/1.1\r", "s").?);
    try std.testing.expect(callbackCode("GET /callback?code=abc&state=x HTTP/1.1", "s") == null);
    try std.testing.expect(callbackCode("GET /callback?code=abc HTTP/1.1", "s") == null);
    try std.testing.expect(callbackCode("POST /callback?code=abc&state=s HTTP/1.1", "s") == null);
    try std.testing.expect(callbackCode("GET /favicon.ico HTTP/1.1", "s") == null);
}
