//! libcurl, loaded when first used.
const std = @import("std");
const builtin = @import("builtin");
const net = @import("net.zig");

const Easy = opaque {};
const SList = opaque {};

const Api = struct {
    global_init: *const fn (c_long) callconv(.c) c_int,
    easy_init: *const fn () callconv(.c) ?*Easy,
    easy_setopt: *const fn (*Easy, c_int, ...) callconv(.c) c_int,
    easy_perform: *const fn (*Easy) callconv(.c) c_int,
    easy_getinfo: *const fn (*Easy, c_int, ...) callconv(.c) c_int,
    easy_reset: *const fn (*Easy) callconv(.c) void,
    easy_cleanup: *const fn (*Easy) callconv(.c) void,
    slist_append: *const fn (?*SList, [*:0]const u8) callconv(.c) ?*SList,
    slist_free_all: *const fn (?*SList) callconv(.c) void,
};

var api: Api = undefined;
var state: std.atomic.Value(u8) = .init(0); // 0 unloaded, 1 loading, 2 ready, 3 missing

fn load() ?*const Api {
    while (true) {
        switch (state.load(.acquire)) {
            2 => return &api,
            3 => return null,
            1 => std.atomic.spinLoopHint(),
            else => if (state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) break,
        }
    }
    const names: []const []const u8 = if (builtin.os.tag == .macos)
        &.{"/usr/lib/libcurl.4.dylib"}
    else
        &.{ "libcurl.so.4", "libcurl-gnutls.so.4" };
    for (names) |name| {
        var lib = std.DynLib.open(name) catch continue;
        var ok = true;
        inline for (@typeInfo(Api).@"struct".field_names, @typeInfo(Api).@"struct".field_types) |field, T| {
            const symbol = comptime "curl_" ++ field;
            const full = comptime if (std.mem.startsWith(u8, field, "slist")) symbol else symbol;
            if (lib.lookup(T, full ++ "")) |f| @field(api, field) = f else ok = false;
        }
        if (ok and api.global_init(3) == 0) {
            state.store(2, .release);
            return &api;
        }
        lib.close();
    }
    state.store(3, .release);
    return null;
}

// Exclusive checkout: libcurl handles can move between threads, never run
// concurrently. Reset clears request pointers while preserving connections.
var idle_handles = [4]std.atomic.Value(?*Easy){ .init(null), .init(null), .init(null), .init(null) };

fn acquire(a: *const Api) ?*Easy {
    for (&idle_handles) |*slot| if (slot.swap(null, .acq_rel)) |h| return h;
    return a.easy_init();
}

fn release(a: *const Api, h: *Easy) void {
    a.easy_reset(h);
    for (&idle_handles) |*slot| if (slot.cmpxchgStrong(null, h, .acq_rel, .acquire) == null) return;
    a.easy_cleanup(h);
}

const opt = struct {
    const writedata = 10001;
    const url = 10002;
    const postfields = 10015;
    const useragent = 10018;
    const httpheader = 10023;
    const headerdata = 10029;
    const customrequest = 10036;
    const xferinfodata = 10057;
    const writefunction = 20011;
    const headerfunction = 20079;
    const xferinfofunction = 20219;
    const low_speed_limit = 19;
    const low_speed_time = 20;
    const noprogress = 43;
    const postfieldsize = 60;
    const connecttimeout = 78;
    const nosignal = 99;
    const info_response_code = 0x200002;
};

const State = struct {
    a: *const Api,
    easy: *Easy,
    sink: net.Sink,
    cancel: ?*std.atomic.Value(bool),
    stopped: bool = false,

    fn status(s: *State) u16 {
        var code: c_long = 0;
        _ = s.a.easy_getinfo(s.easy, opt.info_response_code, &code);
        return @intCast(std.math.clamp(code, 0, 999));
    }

    fn cancelled(s: *State) bool {
        return if (s.cancel) |c| c.load(.acquire) else false;
    }
};

fn onData(ptr: [*]u8, size: usize, n: usize, user: *anyopaque) callconv(.c) usize {
    const s: *State = @ptrCast(@alignCast(user));
    const len = size * n;
    if (s.cancelled() or !s.sink.data(s.sink.ctx, s.status(), ptr[0..len])) {
        s.stopped = true;
        return 0;
    }
    return len;
}

fn onHeader(ptr: [*]u8, size: usize, n: usize, user: *anyopaque) callconv(.c) usize {
    const s: *State = @ptrCast(@alignCast(user));
    const len = size * n;
    if (s.sink.header) |f| {
        const line = std.mem.trimEnd(u8, ptr[0..len], "\r\n");
        if (std.mem.indexOfScalar(u8, line, ':')) |colon|
            f(s.sink.ctx, line[0..colon], std.mem.trim(u8, line[colon + 1 ..], " \t"));
    }
    return len;
}

fn onProgress(user: *anyopaque, _: i64, _: i64, _: i64, _: i64) callconv(.c) c_int {
    const s: *State = @ptrCast(@alignCast(user));
    return if (s.cancelled()) 1 else 0;
}

pub fn stream(gpa: std.mem.Allocator, req: net.Request, sink: net.Sink) net.Error!u16 {
    const a = load() orelse return error.NoHttpClient;
    const easy = acquire(a) orelse return error.OutOfMemory;
    defer release(a, easy);
    var s: State = .{ .a = a, .easy = easy, .sink = sink, .cancel = req.cancel };

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const al = arena.allocator();
    var list: ?*SList = null;
    defer a.slist_free_all(list);
    for (req.headers) |h| {
        const line = try std.fmt.allocPrintSentinel(al, "{s}: {s}", .{ h.name, h.value }, 0);
        list = a.slist_append(list, line.ptr) orelse return error.OutOfMemory;
    }
    // No "Expect: 100-continue" round trip before a large prompt.
    list = a.slist_append(list, "Expect:") orelse return error.OutOfMemory;

    const url = try al.dupeSentinel(u8, req.url, 0);
    const method = try al.dupeSentinel(u8, req.method, 0);
    const set = a.easy_setopt;
    _ = set(easy, opt.url, url.ptr);
    _ = set(easy, opt.useragent, @as([*:0]const u8, "Clover/0.1"));
    _ = set(easy, opt.httpheader, list);
    _ = set(easy, opt.nosignal, @as(c_long, 1));
    _ = set(easy, opt.connecttimeout, @as(c_long, 20));
    _ = set(easy, opt.low_speed_limit, @as(c_long, 1));
    _ = set(easy, opt.low_speed_time, @as(c_long, req.idle_timeout));
    if (std.mem.eql(u8, req.method, "POST")) {
        _ = set(easy, opt.postfieldsize, @as(c_long, @intCast(req.body.len)));
        _ = set(easy, opt.postfields, req.body.ptr);
    } else if (!std.mem.eql(u8, req.method, "GET")) {
        _ = set(easy, opt.customrequest, method.ptr);
    }
    _ = set(easy, opt.writefunction, &onData);
    _ = set(easy, opt.writedata, &s);
    _ = set(easy, opt.headerfunction, &onHeader);
    _ = set(easy, opt.headerdata, &s);
    _ = set(easy, opt.noprogress, @as(c_long, 0));
    _ = set(easy, opt.xferinfofunction, &onProgress);
    _ = set(easy, opt.xferinfodata, &s);

    const rc = a.easy_perform(easy);
    if (s.cancelled()) return error.Cancelled;
    const code = s.status();
    // A sink that has seen enough stops the transfer: not an error.
    if (rc == 0 or s.stopped) return code;
    return error.Network;
}

test "idle curl handles are reused with request state reset" {
    const a = load() orelse return error.SkipZigTest;
    const first = acquire(a) orelse return error.OutOfMemory;
    release(a, first);
    const second = acquire(a) orelse return error.OutOfMemory;
    defer release(a, second);
    try std.testing.expect(first == second);
}
