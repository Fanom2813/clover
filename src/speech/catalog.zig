//! What voice input downloads, when asked to: the engine (sherpa-onnx) and a
//! model. Nothing here ships with Clover. Every file is pinned to a release or
//! revision and checked against its SHA-256 before it is used.
const std = @import("std");
const builtin = @import("builtin");

pub const File = struct {
    url: []const u8,
    /// The name it is kept under.
    name: []const u8,
    size: u64,
    sha256: []const u8,
    /// A .tar.bz2: these members (below its top folder) are taken out.
    take: []const []const u8 = &.{},
};

pub const Kind = enum { moonshine, whisper };

pub const Model = struct {
    id: []const u8,
    title: []const u8,
    detail: []const u8,
    kind: Kind,
    files: []const File,
};

const releases = "https://github.com/k2-fsa/sherpa-onnx/releases/download/";
const whisper_tiny = "https://huggingface.co/csukuangfj/sherpa-onnx-whisper-tiny/resolve/65176e2deb88badc814a94058666cadccc29b61c/";

pub const engine_files = [_][]const u8{ "libonnxruntime.dylib", "libsherpa-onnx-c-api.dylib" };

fn engineOf(comptime arch: []const u8, size: u64, sha256: []const u8) File {
    return .{
        .url = releases ++ "v2.0.3/sherpa-onnx-v2.0.3-osx-" ++ arch ++ "-shared-lib.tar.bz2",
        .name = "engine.tar.bz2",
        .size = size,
        .sha256 = sha256,
        .take = &.{ "lib/libonnxruntime.dylib", "lib/libsherpa-onnx-c-api.dylib" },
    };
}

/// The engine for this computer; null where voice input is not built yet.
pub const engine: ?File = if (builtin.os.tag != .macos) null else switch (builtin.cpu.arch) {
    .x86_64 => engineOf("x64", 10281635, "eb9aaf3fcad6d81d38425356dacaaddc507516c8f8b222128d0f473c5199ca2a"),
    .aarch64 => engineOf("arm64", 8997173, "632ea83f617d9995f01a889cc61f19579e64b0964f67e84a3526a94a049d0c70"),
    else => null,
};

pub const models = [_]Model{
    .{
        .id = "en",
        .title = "English",
        .detail = "Moonshine Tiny (MIT licence)",
        .kind = .moonshine,
        .files = &.{.{
            .url = releases ++ "asr-models/sherpa-onnx-moonshine-tiny-en-quantized-2026-02-27.tar.bz2",
            .name = "model.tar.bz2",
            .size = 29858559,
            .sha256 = "9ec31b342d8fa3240c3b81b8f82e1cf7e3ac467c93ca5a999b741d5887164f8d",
            .take = &.{ "encoder_model.ort", "decoder_model_merged.ort", "tokens.txt" },
        }},
    },
    .{
        .id = "multi",
        .title = "Other languages",
        .detail = "Whisper Tiny, multilingual (MIT licence); finds the language by itself",
        .kind = .whisper,
        .files = &.{
            .{ .url = whisper_tiny ++ "tiny-encoder.int8.onnx", .name = "tiny-encoder.int8.onnx", .size = 12937772, .sha256 = "d24fb083ae3b1041fc24e97971d60e280c9342201fbb67b0ab428a8b4a51a434" },
            .{ .url = whisper_tiny ++ "tiny-decoder.int8.onnx", .name = "tiny-decoder.int8.onnx", .size = 89855401, .sha256 = "d2fece8dd42771f1df975c6c0445770d0c292bf7547c2cae04a6c0cc57540925" },
            .{ .url = whisper_tiny ++ "tiny-tokens.txt", .name = "tiny-tokens.txt", .size = 816730, .sha256 = "b34b360dbb493e781e479794586d661700670d65564001f23024971d1f2fa126" },
        },
    },
};

pub fn find(id: []const u8) ?*const Model {
    for (&models) |*m| if (std.mem.eql(u8, m.id, id)) return m;
    return null;
}

/// The names a model's files have once in place.
pub fn installed(m: *const Model) []const []const u8 {
    return switch (m.kind) {
        .moonshine => &.{ "encoder_model.ort", "decoder_model_merged.ort", "tokens.txt" },
        .whisper => &.{ "tiny-encoder.int8.onnx", "tiny-decoder.int8.onnx", "tiny-tokens.txt" },
    };
}

test "every download is pinned" {
    for (models) |m| for (m.files) |f| {
        try std.testing.expect(std.mem.startsWith(u8, f.url, "https://"));
        try std.testing.expectEqual(64, f.sha256.len);
    };
    if (engine) |e| try std.testing.expectEqual(64, e.sha256.len);
}
