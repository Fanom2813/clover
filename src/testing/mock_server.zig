//! A loopback HTTP server for tests, answering by path.
const std = @import("std");
const Io = std.Io;

pub const Reply = struct {
    status: u16 = 200,
    keep_alive: bool = false,
    headers: []const u8 = "Content-Type: application/json\r\n",
    body: []const u8,
};

pub const Server = struct {
    io: Io,
    server: Io.net.Server,
    port: u16,
    thread: std.Thread = undefined,
    accepted: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    handler: *const fn (path: []const u8, head: []const u8, body: []const u8) Reply,

    pub fn start(gpa: std.mem.Allocator, io: Io, handler: *const fn ([]const u8, []const u8, []const u8) Reply) !*Server {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        const server = try address.listen(io, .{});
        const s = try gpa.create(Server);
        s.* = .{ .io = io, .server = server, .port = server.socket.address.getPort(), .handler = handler };
        s.thread = try std.Thread.spawn(.{}, run, .{s});
        return s;
    }

    pub fn stop(s: *Server, gpa: std.mem.Allocator) void {
        s.stopping.store(true, .release);
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(s.port) };
        if (address.connect(s.io, .{ .mode = .stream })) |c| c.close(s.io) else |_| {}
        s.thread.join();
        s.server.deinit(s.io);
        gpa.destroy(s);
    }

    fn run(s: *Server) void {
        while (true) {
            const stream = s.server.accept(s.io) catch return;
            defer stream.close(s.io);
            if (s.stopping.load(.acquire)) return;
            _ = s.accepted.fetchAdd(1, .acq_rel);
            while (s.serve(stream) catch false) {}
        }
    }

    fn serve(s: *Server, stream: Io.net.Stream) !bool {
        var in: [64 * 1024]u8 = undefined;
        var reader = stream.reader(s.io, &in);
        const r = &reader.interface;
        var head: [8192]u8 = undefined;
        var n: usize = 0;
        var length: usize = 0;
        while (true) {
            const line = try r.takeDelimiterInclusive('\n');
            if (n + line.len > head.len) return error.TooBig;
            @memcpy(head[n..][0..line.len], line);
            n += line.len;
            if (std.ascii.startsWithIgnoreCase(line, "content-length:"))
                length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[15..], " \r\n"), 10);
            if (line.len <= 2) break;
        }
        var body: [32 * 1024]u8 = undefined;
        if (length > body.len) return error.TooBig;
        try r.readSliceAll(body[0..length]);
        var parts = std.mem.splitScalar(u8, head[0..n], ' ');
        _ = parts.next();
        const path = parts.next() orelse return false;
        const reply = s.handler(path, head[0..n], body[0..length]);
        var out: [4096]u8 = undefined;
        var writer = stream.writer(s.io, &out);
        const w = &writer.interface;
        try w.print("HTTP/1.1 {d} X\r\n{s}Content-Length: {d}\r\nConnection: {s}\r\n\r\n", .{ reply.status, reply.headers, reply.body.len, if (reply.keep_alive) "keep-alive" else "close" });
        try w.writeAll(reply.body);
        try w.flush();
        return reply.keep_alive;
    }
};
