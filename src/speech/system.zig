//! The platform's own speech recognition: Apple's Speech framework, loaded the
//! first time it is used. Everything here runs on the main thread, and the
//! framework answers there too.
const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.os.tag == .macos;

const id = ?*anyopaque;
const SEL = ?*anyopaque;
extern "c" fn objc_getClass(name: [*:0]const u8) id;
extern "c" fn sel_registerName(name: [*:0]const u8) SEL;
extern "c" fn objc_msgSend() void;

fn msg(comptime R: type, target: id, selector: [*:0]const u8, args: anytype) R {
    const fields = @typeInfo(@TypeOf(args)).@"struct".field_types;
    const params = comptime blk: {
        var p: [fields.len + 2]type = undefined;
        p[0] = id;
        p[1] = SEL;
        for (fields, 0..) |F, i| p[i + 2] = F;
        break :blk p;
    };
    const Fn = @Fn(&params, &@splat(.{}), R, .{ .@"callconv" = .c });
    const f: *const Fn = @ptrCast(&objc_msgSend);
    return @call(.auto, f, .{ target, sel_registerName(selector) } ++ args);
}

fn string(s: [*:0]const u8) id {
    return msg(id, objc_getClass("NSString"), "stringWithUTF8String:", .{s});
}

/// An Objective-C block that captures nothing (the layout clang gives one).
pub const Block = extern struct {
    isa: *anyopaque,
    flags: c_int = 1 << 28, // global: never copied or freed
    reserved: c_int = 0,
    invoke: *const anyopaque,
    descriptor: *const Descriptor = &descriptor_value,

    const Descriptor = extern struct { reserved: c_ulong = 0, size: c_ulong };
    const descriptor_value: Descriptor = .{ .size = @sizeOf(Block) };

    pub fn init(invoke: *const anyopaque) Block {
        return .{ .isa = @extern(*anyopaque, .{ .name = "_NSConcreteGlobalBlock" }), .invoke = invoke };
    }
};

/// The one request in hand.
const Pending = struct {
    recognizer: id = null,
    task: id = null,
    done: bool = false,
    text: [8192]u8 = undefined,
    len: usize = 0,
    failure: [300]u8 = undefined,
    failure_len: usize = 0,
    wake: ?*const fn (*anyopaque) void = null,
    wake_ctx: ?*anyopaque = null,
};
var pending: Pending = .{};
var recognized: Block = undefined;
var asked: Block = undefined;

fn utf8(s: id) []const u8 {
    const p = msg(?[*:0]const u8, s, "UTF8String", .{}) orelse return "";
    return std.mem.span(p);
}

fn keep(buf: []u8, s: []const u8) usize {
    const n = @min(buf.len, s.len);
    @memcpy(buf[0..n], s[0..n]);
    return n;
}

fn onResult(_: *Block, result: id, failure: id) callconv(.c) void {
    if (pending.done) return;
    if (result != null) {
        if (!msg(bool, result, "isFinal", .{})) return;
        const best = msg(id, result, "bestTranscription", .{});
        pending.len = keep(&pending.text, utf8(msg(id, best, "formattedString", .{})));
    } else if (failure != null) {
        pending.failure_len = keep(&pending.failure, utf8(msg(id, failure, "localizedDescription", .{})));
    } else return;
    pending.done = true;
    if (pending.wake) |wake| wake(pending.wake_ctx.?);
}

fn onAsked(_: *Block, _: c_long) callconv(.c) void {}

pub const Error = error{ Unsupported, NotBundled, Denied, Asked, Unavailable };

/// Whether the user allows it, asking macOS the first time.
pub fn authorize() Error!void {
    if (!supported) return error.Unsupported;
    const bundle = msg(id, objc_getClass("NSBundle"), "mainBundle", .{});
    if (msg(id, bundle, "objectForInfoDictionaryKey:", .{string("NSSpeechRecognitionUsageDescription")}) == null) return error.NotBundled;
    var framework = std.DynLib.open("/System/Library/Frameworks/Speech.framework/Speech") catch return error.Unsupported;
    _ = &framework;
    const class = objc_getClass("SFSpeechRecognizer") orelse return error.Unsupported;
    // 0 not asked, 1 denied, 2 restricted, 3 allowed.
    switch (msg(c_long, class, "authorizationStatus", .{})) {
        3 => {},
        0 => {
            asked = .init(@ptrCast(&onAsked));
            msg(void, class, "requestAuthorization:", .{@as(*Block, &asked)});
            return error.Asked;
        },
        else => return error.Denied,
    }
}

/// Starts reading the WAV at `path`. `wake` is called when `take` has an
/// answer. True if the audio stays on this computer.
pub fn start(path: [*:0]const u8, wake: *const fn (*anyopaque) void, wake_ctx: *anyopaque) Error!bool {
    if (!supported) return error.Unsupported;
    try authorize();
    cancel();
    // The user's own language.
    const recognizer = msg(id, msg(id, objc_getClass("SFSpeechRecognizer"), "alloc", .{}), "init", .{}) orelse return error.Unavailable;
    errdefer msg(void, recognizer, "release", .{});
    if (!msg(bool, recognizer, "isAvailable", .{})) return error.Unavailable;
    const url = msg(id, objc_getClass("NSURL"), "fileURLWithPath:", .{string(path)});
    const request = msg(id, msg(id, objc_getClass("SFSpeechURLRecognitionRequest"), "alloc", .{}), "initWithURL:", .{url}) orelse return error.Unavailable;
    defer msg(void, request, "release", .{});
    msg(void, request, "setShouldReportPartialResults:", .{false});
    const local = msg(bool, recognizer, "supportsOnDeviceRecognition", .{});
    if (local) msg(void, request, "setRequiresOnDeviceRecognition:", .{true});
    pending = .{ .recognizer = recognizer, .wake = wake, .wake_ctx = wake_ctx };
    recognized = .init(@ptrCast(&onResult));
    pending.task = msg(id, msg(id, recognizer, "recognitionTaskWithRequest:resultHandler:", .{ request, @as(*Block, &recognized) }), "retain", .{});
    return local;
}

pub const Answer = struct { text: []const u8 = "", failure: []const u8 = "" };

/// The answer, once there is one; valid until the next `start`.
pub fn take() ?Answer {
    if (!supported) return null;
    if (!pending.done) return null;
    const out: Answer = .{ .text = pending.text[0..pending.len], .failure = pending.failure[0..pending.failure_len] };
    release();
    pending.done = false;
    return out;
}

pub fn cancel() void {
    if (!supported) return;
    pending.done = true;
    if (pending.task) |t| msg(void, t, "cancel", .{});
    release();
    pending.done = false;
}

fn release() void {
    if (!supported) return;
    if (pending.task) |t| msg(void, t, "release", .{});
    if (pending.recognizer) |r| msg(void, r, "release", .{});
    pending.task = null;
    pending.recognizer = null;
}

pub fn explain(e: Error) []const u8 {
    return switch (e) {
        error.Unsupported => "The system's speech recognition is only used on macOS so far.",
        error.NotBundled => "Voice input needs the Clover.app bundle (sh tools/bundle.sh).",
        error.Denied => "Clover may not use speech recognition. Allow it in System Settings, Privacy & Security, Speech Recognition.",
        error.Asked => "macOS is asking to allow speech recognition. Answer it, then record again.",
        error.Unavailable => "Speech recognition is not available right now. Check that Dictation is turned on in System Settings.",
    };
}

// Foundation calls the block itself: this proves the layout is one it takes.
var visited: usize = 0;
fn onVisit(_: *Block, _: id, _: c_ulong, _: *bool) callconv(.c) void {
    visited += 1;
}

test "Foundation calls our block" {
    if (!supported) return error.SkipZigTest;
    var block: Block = .init(@ptrCast(&onVisit));
    var array = msg(id, objc_getClass("NSMutableArray"), "array", .{});
    msg(void, array, "addObject:", .{string("a")});
    msg(void, array, "addObject:", .{string("b")});
    _ = &array;
    msg(void, array, "enumerateObjectsUsingBlock:", .{&block});
    try std.testing.expectEqual(2, visited);
}
