//! WinHTTP, Windows' own client.
const std = @import("std");
const net = @import("net.zig");

const H = ?*anyopaque;
const W = [*:0]const u16;
extern "winhttp" fn WinHttpOpen(agent: ?W, access: u32, proxy: ?W, bypass: ?W, flags: u32) callconv(.winapi) H;
extern "winhttp" fn WinHttpConnect(s: H, server: W, port: u16, reserved: u32) callconv(.winapi) H;
extern "winhttp" fn WinHttpOpenRequest(c: H, verb: W, object: W, version: ?W, referrer: ?W, types: ?*anyopaque, flags: u32) callconv(.winapi) H;
extern "winhttp" fn WinHttpSetTimeouts(h: H, resolve: i32, connect: i32, send: i32, receive: i32) callconv(.winapi) i32;
extern "winhttp" fn WinHttpSetOption(h: H, option: u32, buf: *const anyopaque, len: u32) callconv(.winapi) i32;
extern "winhttp" fn WinHttpSendRequest(r: H, headers: ?W, headers_len: u32, body: ?*const anyopaque, body_len: u32, total: u32, context: usize) callconv(.winapi) i32;
extern "winhttp" fn WinHttpReceiveResponse(r: H, reserved: ?*anyopaque) callconv(.winapi) i32;
extern "winhttp" fn WinHttpQueryHeaders(r: H, level: u32, name: ?W, buf: ?*anyopaque, len: *u32, index: ?*u32) callconv(.winapi) i32;
extern "winhttp" fn WinHttpReadData(r: H, buf: [*]u8, len: u32, read: *u32) callconv(.winapi) i32;
extern "winhttp" fn WinHttpCloseHandle(h: H) callconv(.winapi) i32;

fn wide(a: std.mem.Allocator, s: []const u8) net.Error![:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(a, s) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidUtf8 => error.BadUrl,
    };
}

pub fn stream(gpa: std.mem.Allocator, req: net.Request, sink: net.Sink) net.Error!u16 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const uri = std.Uri.parse(req.url) catch return error.BadUrl;
    const tls = std.mem.eql(u8, uri.scheme, "https");
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = (uri.host orelse return error.BadUrl).toRaw(&host_buf) catch return error.BadUrl;
    // Path and query as written in the URL.
    const after = req.url[uri.scheme.len + 3 ..];
    const path = if (std.mem.indexOfScalar(u8, after, '/')) |i| after[i..] else "/";

    // WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY
    const session = WinHttpOpen(try wide(a, "Clover/0.1"), 4, null, null, 0) orelse return error.NoHttpClient;
    defer _ = WinHttpCloseHandle(session);
    const idle: i32 = @intCast(req.idle_timeout * 1000);
    _ = WinHttpSetTimeouts(session, 20_000, 20_000, idle, idle);
    const conn = WinHttpConnect(session, try wide(a, host), uri.port orelse if (tls) 443 else 80, 0) orelse return error.Network;
    defer _ = WinHttpCloseHandle(conn);
    const r = WinHttpOpenRequest(conn, try wide(a, req.method), try wide(a, path), null, null, null, if (tls) 0x00800000 else 0) orelse return error.Network;
    defer _ = WinHttpCloseHandle(r);
    // WINHTTP_OPTION_REDIRECT_POLICY = never
    const never: u32 = 0;
    _ = WinHttpSetOption(r, 88, &never, @sizeOf(u32));

    var headers: std.ArrayList(u8) = .empty;
    for (req.headers) |h| try headers.print(a, "{s}: {s}\r\n", .{ h.name, h.value });
    const wheaders = try wide(a, headers.items);
    const len: u32 = std.math.cast(u32, req.body.len) orelse return error.BadUrl;
    if (WinHttpSendRequest(r, wheaders, @intCast(wheaders.len), req.body.ptr, len, len, 0) == 0) return error.Network;
    if (WinHttpReceiveResponse(r, null) == 0) return error.Network;

    var status: u32 = 0;
    var size: u32 = @sizeOf(u32);
    // WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER
    if (WinHttpQueryHeaders(r, 19 | 0x20000000, null, &status, &size, null) == 0) return error.Network;

    if (sink.header) |f| {
        var need: u32 = 0;
        _ = WinHttpQueryHeaders(r, 22, null, null, &need, null); // RAW_HEADERS_CRLF
        if (need > 0 and need < 1 << 20) {
            const buf = try a.alloc(u16, need / 2 + 1);
            if (WinHttpQueryHeaders(r, 22, null, buf.ptr, &need, null) != 0) {
                const text = std.unicode.utf16LeToUtf8Alloc(a, buf[0 .. need / 2]) catch return error.OutOfMemory;
                var lines = std.mem.splitSequence(u8, text, "\r\n");
                while (lines.next()) |line| if (std.mem.indexOfScalar(u8, line, ':')) |c|
                    f(sink.ctx, line[0..c], std.mem.trim(u8, line[c + 1 ..], " \t"));
            }
        }
    }

    var chunk: [8192]u8 = undefined;
    while (true) {
        if (req.cancel) |c| if (c.load(.acquire)) return error.Cancelled;
        var n: u32 = 0;
        if (WinHttpReadData(r, &chunk, chunk.len, &n) == 0) return error.Network;
        if (n == 0) break;
        if (!sink.data(sink.ctx, @intCast(status), chunk[0..n])) break;
    }
    return @intCast(status);
}
