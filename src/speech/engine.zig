//! sherpa-onnx's C API, from the libraries downloaded for voice input. Only
//! the worker process loads them, so ending it returns all their memory.
const std = @import("std");
const c = @import("sherpa");
const catalog = @import("catalog.zig");

pub const Engine = struct {
    lib: std.DynLib,
    api: Api,
    recognizer: *const c.SherpaOnnxOfflineRecognizer,

    const Api = struct {
        SherpaOnnxCreateOfflineRecognizer: *const @TypeOf(c.SherpaOnnxCreateOfflineRecognizer),
        SherpaOnnxDestroyOfflineRecognizer: *const @TypeOf(c.SherpaOnnxDestroyOfflineRecognizer),
        SherpaOnnxCreateOfflineStream: *const @TypeOf(c.SherpaOnnxCreateOfflineStream),
        SherpaOnnxDestroyOfflineStream: *const @TypeOf(c.SherpaOnnxDestroyOfflineStream),
        SherpaOnnxReadWave: *const @TypeOf(c.SherpaOnnxReadWave),
        SherpaOnnxFreeWave: *const @TypeOf(c.SherpaOnnxFreeWave),
        SherpaOnnxAcceptWaveformOffline: *const @TypeOf(c.SherpaOnnxAcceptWaveformOffline),
        SherpaOnnxDecodeOfflineStream: *const @TypeOf(c.SherpaOnnxDecodeOfflineStream),
        SherpaOnnxGetOfflineStreamResult: *const @TypeOf(c.SherpaOnnxGetOfflineStreamResult),
        SherpaOnnxDestroyOfflineRecognizerResult: *const @TypeOf(c.SherpaOnnxDestroyOfflineRecognizerResult),
    };

    pub fn load(a: std.mem.Allocator, engine_dir: []const u8, model_dir: []const u8, kind: catalog.Kind) !Engine {
        // The library finds onnxruntime beside itself (@loader_path).
        var lib = try std.DynLib.open(try std.fs.path.join(a, &.{ engine_dir, "libsherpa-onnx-c-api.dylib" }));
        errdefer lib.close();
        var api: Api = undefined;
        inline for (@typeInfo(Api).@"struct".field_names, @typeInfo(Api).@"struct".field_types) |name, T| {
            @field(api, name) = lib.lookup(T, name ++ "") orelse return error.WrongLibrary;
        }
        const names = catalog.installed(catalog.find(if (kind == .moonshine) "en" else "multi").?);
        var paths: [3][:0]const u8 = undefined;
        for (names, &paths) |n, *p| p.* = try std.fs.path.joinZ(a, &.{ model_dir, n });

        var config = std.mem.zeroes(c.SherpaOnnxOfflineRecognizerConfig);
        config.feat_config.sample_rate = 16000;
        config.feat_config.feature_dim = 80;
        config.decoding_method = "greedy_search";
        config.model_config.num_threads = 2;
        config.model_config.provider = "cpu";
        config.model_config.tokens = paths[2].ptr;
        switch (kind) {
            .moonshine => {
                config.model_config.moonshine.encoder = paths[0].ptr;
                config.model_config.moonshine.merged_decoder = paths[1].ptr;
            },
            .whisper => {
                config.model_config.whisper.encoder = paths[0].ptr;
                config.model_config.whisper.decoder = paths[1].ptr;
                config.model_config.whisper.language = "";
                config.model_config.whisper.task = "transcribe";
            },
        }
        const recognizer = api.SherpaOnnxCreateOfflineRecognizer(&config) orelse return error.ModelRefused;
        return .{ .lib = lib, .api = api, .recognizer = recognizer };
    }

    /// What was said in the WAV file at `path`, allocated in `a`.
    pub fn transcribe(e: *Engine, a: std.mem.Allocator, path: [:0]const u8) ![]const u8 {
        const wave = e.api.SherpaOnnxReadWave(path.ptr) orelse return error.BadAudio;
        defer e.api.SherpaOnnxFreeWave(wave);
        const stream = e.api.SherpaOnnxCreateOfflineStream(e.recognizer) orelse return error.OutOfMemory;
        defer e.api.SherpaOnnxDestroyOfflineStream(stream);
        e.api.SherpaOnnxAcceptWaveformOffline(stream, wave.*.sample_rate, wave.*.samples, wave.*.num_samples);
        e.api.SherpaOnnxDecodeOfflineStream(e.recognizer, stream);
        const result = e.api.SherpaOnnxGetOfflineStreamResult(stream) orelse return error.NoResult;
        defer e.api.SherpaOnnxDestroyOfflineRecognizerResult(result);
        const text: [*:0]const u8 = result.*.text orelse return "";
        return a.dupe(u8, std.mem.trim(u8, std.mem.span(text), " \t\r\n"));
    }
};
