//! The microphone, through AVFoundation (macOS), written as 16 kHz mono WAV.
//! The framework is loaded the first time something is recorded, not at start.
const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.os.tag == .macos;
/// Whisper hears at most 30 seconds at once.
pub const max_seconds = 30;

pub const Error = error{ NotBundled, Denied, NoMicrophone, Unsupported };

const id = ?*anyopaque;
const SEL = ?*anyopaque;
extern "c" fn objc_getClass(name: [*:0]const u8) id;
extern "c" fn sel_registerName(name: [*:0]const u8) SEL;
extern "c" fn objc_msgSend() void;

fn msg(comptime R: type, target: id, selector: [*:0]const u8, args: anytype) R {
    const A = @TypeOf(args);
    const fields = @typeInfo(A).@"struct".field_types;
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

fn number(v: c_long) id {
    return msg(id, objc_getClass("NSNumber"), "numberWithLong:", .{v});
}

pub const Recorder = struct {
    object: id,

    pub fn start(path: [*:0]const u8) Error!Recorder {
        if (!supported) return error.Unsupported;
        // macOS ends a program that opens the microphone without saying why.
        const bundle = msg(id, objc_getClass("NSBundle"), "mainBundle", .{});
        if (msg(id, bundle, "objectForInfoDictionaryKey:", .{string("NSMicrophoneUsageDescription")}) == null) return error.NotBundled;
        var framework = std.DynLib.open("/System/Library/Frameworks/AVFoundation.framework/AVFoundation") catch return error.Unsupported;
        _ = &framework;
        // 2: the user said no. 0 (not asked yet) makes macOS ask now.
        const status = msg(c_long, objc_getClass("AVCaptureDevice"), "authorizationStatusForMediaType:", .{string("soun")});
        if (status == 1 or status == 2) return error.Denied;

        const settings = msg(id, objc_getClass("NSMutableDictionary"), "dictionary", .{});
        const pairs = [_]struct { [*:0]const u8, c_long }{
            .{ "AVFormatIDKey", 0x6c70636d }, // 'lpcm'
            .{ "AVSampleRateKey", 16000 },
            .{ "AVNumberOfChannelsKey", 1 },
            .{ "AVLinearPCMBitDepthKey", 16 },
            .{ "AVLinearPCMIsFloatKey", 0 },
            .{ "AVLinearPCMIsBigEndianKey", 0 },
        };
        for (pairs) |p| msg(void, settings, "setObject:forKey:", .{ number(p[1]), string(p[0]) });
        const url = msg(id, objc_getClass("NSURL"), "fileURLWithPath:", .{string(path)});
        const alloc = msg(id, objc_getClass("AVAudioRecorder"), "alloc", .{});
        const object = msg(id, alloc, "initWithURL:settings:error:", .{ url, settings, @as(id, null) }) orelse return error.NoMicrophone;
        if (!msg(bool, object, "recordForDuration:", .{@as(f64, max_seconds)})) {
            msg(void, object, "release", .{});
            return error.NoMicrophone;
        }
        return .{ .object = object };
    }

    /// False once the time limit has ended it.
    pub fn recording(r: Recorder) bool {
        if (!supported) return false;
        return msg(bool, r.object, "isRecording", .{});
    }

    pub fn stop(r: Recorder) void {
        if (!supported) return;
        msg(void, r.object, "stop", .{});
        msg(void, r.object, "release", .{});
    }
};

pub fn explain(e: Error) []const u8 {
    return switch (e) {
        error.NotBundled => "Voice input needs the Clover.app bundle (sh tools/bundle.sh).",
        error.Denied => "Clover may not use the microphone. Allow it in System Settings, Privacy & Security, Microphone.",
        error.NoMicrophone => "No microphone could be opened.",
        error.Unsupported => "Voice input is only built for macOS so far.",
    };
}
