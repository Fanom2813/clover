//! Transcription by a service the user has a key for, or one on this machine:
//! the OpenAI-style `POST <base>/audio/transcriptions`. The recording leaves
//! the computer unless the address is local.
const std = @import("std");
const net = @import("../core/net.zig");
const secrets = @import("../core/secrets.zig");
const util = @import("../core/util.zig");
const worker = @import("worker.zig");

pub const presets = [_]struct { name: []const u8, url: []const u8, model: []const u8 }{
    .{ .name = "Groq", .url = "https://api.groq.com/openai/v1", .model = "whisper-large-v3-turbo" },
    .{ .name = "OpenAI", .url = "https://api.openai.com/v1", .model = "whisper-1" },
};

/// Where the key for `url` is kept. Named by host, so a key saved for one
/// service is never sent to another when the address is changed.
pub fn account(buf: []u8, url: []const u8) ?[]const u8 {
    const uri = std.Uri.parse(url) catch return null;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = (uri.host orelse return null).toRaw(&host_buf) catch return null;
    if (host.len == 0) return null;
    return std.fmt.bufPrint(buf, "speech:{s}:{d}", .{ host, uri.port orelse 0 }) catch null;
}

/// The words in `wav`. Everything, the answer included, is allocated in `a`.
pub fn transcribe(gpa: std.mem.Allocator, a: std.mem.Allocator, url: []const u8, model: []const u8, key: ?[]const u8, wav: []const u8, cancel: *std.atomic.Value(bool)) !worker.Reply {
    // A random mark between the parts, which the audio cannot be made to hold.
    const boundary = "clover-7f3a1c9e5b2d4806a1";
    if (std.mem.indexOfAny(u8, model, "\r\n") != null) return .{ .@"error" = "The model name is not valid." };
    var body: std.ArrayList(u8) = .empty;
    try body.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n{s}\r\n", .{ boundary, model });
    try body.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n", .{boundary});
    try body.appendSlice(a, wav);
    try body.print(a, "\r\n--{s}--\r\n", .{boundary});

    var headers: std.ArrayList(net.Header) = .empty;
    try headers.append(a, .{ .name = "Content-Type", .value = "multipart/form-data; boundary=" ++ boundary });
    var bearer: []u8 = &.{};
    defer std.crypto.secureZero(u8, bearer);
    if (key) |k| {
        bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{k});
        try headers.append(a, .{ .name = "Authorization", .value = bearer });
    }
    const endpoint = try std.fmt.allocPrint(a, "{s}/audio/transcriptions", .{std.mem.trimEnd(u8, url, "/")});
    const answer = net.fetch(gpa, .{ .method = "POST", .url = endpoint, .headers = headers.items, .body = body.items, .cancel = cancel }, 1 << 20) catch |e| return .{ .@"error" = switch (e) {
        error.BadUrl => "The address must be https (plain http only for this computer).",
        else => "The service could not be reached.",
    } };
    defer answer.deinit(gpa);
    if (answer.status == 401 or answer.status == 403) return .{ .@"error" = "The service refused the API key." };
    if (answer.status >= 300) return .{ .@"error" = try std.fmt.allocPrint(a, "The service answered HTTP {d}.", .{answer.status}) };
    const said = util.fromJson(struct { text: []const u8 }, a, try a.dupe(u8, answer.body)) catch return .{ .@"error" = "The service's answer had no text." };
    return .{ .text = std.mem.trim(u8, said.text, " \t\r\n") };
}

test "a key belongs to one host" {
    var buf: [300]u8 = undefined;
    try std.testing.expectEqualStrings("speech:api.groq.com:0", account(&buf, "https://api.groq.com/openai/v1").?);
    try std.testing.expectEqualStrings("speech:localhost:8000", account(&buf, "http://localhost:8000/v1").?);
    try std.testing.expect(account(&buf, "not a url") == null);
}
