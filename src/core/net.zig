//! Streaming HTTP through the system's own client: libcurl on macOS and
//! Linux (loaded at run time), WinHTTP on Windows. The system brings TLS,
//! certificates and proxies, and the binary carries neither.
const std = @import("std");
const builtin = @import("builtin");

const impl = if (builtin.os.tag == .windows) @import("net_winhttp.zig") else @import("net_curl.zig");

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Request = struct {
    method: []const u8 = "GET",
    url: []const u8,
    headers: []const Header = &.{},
    body: []const u8 = "",
    /// Seconds without a byte before giving up.
    idle_timeout: u32 = 90,
    /// Set from another thread to abort.
    cancel: ?*std.atomic.Value(bool) = null,
};

/// Receives the answer on the calling thread as it arrives.
pub const Sink = struct {
    ctx: *anyopaque,
    /// One response header, name as sent.
    header: ?*const fn (*anyopaque, name: []const u8, value: []const u8) void = null,
    /// A piece of the body; `status` is the response's. Return false to stop.
    data: *const fn (*anyopaque, status: u16, bytes: []const u8) bool,
};

pub const Error = error{ NoHttpClient, BadUrl, Network, Cancelled, OutOfMemory };

/// Performs the request and returns the HTTP status. Redirects are not
/// followed: a key goes only to the host it was meant for.
pub fn stream(gpa: std.mem.Allocator, req: Request, sink: Sink) Error!u16 {
    try checkUrl(req.url);
    for (req.headers) |h| {
        // No header injection from a pasted key or a config value.
        if (std.mem.indexOfAny(u8, h.value, "\r\n\x00") != null) return error.BadUrl;
        if (std.mem.indexOfAny(u8, h.name, "\r\n\x00:") != null) return error.BadUrl;
    }
    return impl.stream(gpa, req, sink);
}

/// https anywhere; plain http only to this machine.
pub fn checkUrl(url: []const u8) Error!void {
    if (std.mem.indexOfAny(u8, url, "\r\n\x00 ") != null) return error.BadUrl;
    const uri = std.Uri.parse(url) catch return error.BadUrl;
    if (uri.user != null or uri.password != null) return error.BadUrl;
    var buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = (uri.host orelse return error.BadUrl).toRaw(&buf) catch return error.BadUrl;
    if (std.mem.eql(u8, uri.scheme, "https")) return;
    if (!std.mem.eql(u8, uri.scheme, "http")) return error.BadUrl;
    for ([_][]const u8{ "localhost", "127.0.0.1", "[::1]", "::1" }) |l| if (std.mem.eql(u8, host, l)) return;
    return error.BadUrl;
}

pub const Response = struct {
    status: u16,
    body: []u8,
    pub fn deinit(r: Response, gpa: std.mem.Allocator) void {
        gpa.free(r.body);
    }
};

/// A whole answer, at most `max` bytes of it.
pub fn fetch(gpa: std.mem.Allocator, req: Request, max: usize) Error!Response {
    const Collect = struct {
        gpa: std.mem.Allocator,
        out: std.ArrayList(u8) = .empty,
        max: usize,
        failed: bool = false,
        fn data(p: *anyopaque, _: u16, bytes: []const u8) bool {
            const c: *@This() = @ptrCast(@alignCast(p));
            if (c.out.items.len + bytes.len > c.max) {
                c.failed = true;
                return false;
            }
            c.out.appendSlice(c.gpa, bytes) catch {
                c.failed = true;
                return false;
            };
            return true;
        }
    };
    var c: Collect = .{ .gpa = gpa, .max = max };
    errdefer c.out.deinit(gpa);
    const status = stream(gpa, req, .{ .ctx = &c, .data = Collect.data }) catch |e| {
        if (c.failed) return error.Network;
        return e;
    };
    return .{ .status = status, .body = try c.out.toOwnedSlice(gpa) };
}

test "only https, and http to this machine" {
    try checkUrl("https://api.groq.com/openai/v1");
    try checkUrl("http://localhost:11434/v1");
    try checkUrl("http://127.0.0.1:1/x");
    try std.testing.expectError(error.BadUrl, checkUrl("http://example.com"));
    try std.testing.expectError(error.BadUrl, checkUrl("https://user:pw@example.com"));
    try std.testing.expectError(error.BadUrl, checkUrl("file:///etc/passwd"));
    try std.testing.expectError(error.BadUrl, checkUrl("https://a b"));
}
