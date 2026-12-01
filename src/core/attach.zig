//! Files put into a prompt: text is quoted to the model, pictures are sent as
//! pictures. They are read when attached and kept inside the chat's own file.
const std = @import("std");

pub const Attachment = struct {
    name: []const u8,
    /// Empty for text; the picture's type otherwise.
    mime: []const u8 = "",
    /// The text itself, or the picture in base64.
    data: []const u8,
};

pub const max_files = 5;
pub const max_text = 200 * 1024;
pub const max_image = 4 * 1024 * 1024;

pub const Error = error{ TooBig, Unreadable, NotSupported, OutOfMemory };

/// Reads the file at `path`; the result lives in `a`.
pub fn load(a: std.mem.Allocator, io: std.Io, path: []const u8) Error!Attachment {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_image + 1)) catch |e| return switch (e) {
        error.StreamTooLong => error.TooBig,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unreadable,
    };
    const name = try a.dupe(u8, std.fs.path.basename(path));
    return of(a, name, bytes);
}

/// What the bytes are is read from them, not from the name.
pub fn of(a: std.mem.Allocator, name: []const u8, bytes: []const u8) Error!Attachment {
    if (imageType(bytes)) |mime| {
        if (bytes.len > max_image) return error.TooBig;
        const encoder = std.base64.standard.Encoder;
        const out = try a.alloc(u8, encoder.calcSize(bytes.len));
        return .{ .name = name, .mime = mime, .data = encoder.encode(out, bytes) };
    }
    if (std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) return error.NotSupported;
    if (bytes.len > max_text) return error.TooBig;
    return .{ .name = name, .data = bytes };
}

fn imageType(b: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, b, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, b, "\xff\xd8\xff")) return "image/jpeg";
    if (std.mem.startsWith(u8, b, "GIF8")) return "image/gif";
    if (b.len > 12 and std.mem.startsWith(u8, b, "RIFF") and std.mem.eql(u8, b[8..12], "WEBP")) return "image/webp";
    return null;
}

pub fn explain(e: Error) []const u8 {
    return switch (e) {
        error.TooBig => "is too big (200 KB of text, 4 MB for a picture)",
        error.Unreadable => "could not be read",
        error.NotSupported => "is neither text nor a PNG, JPEG, GIF or WebP picture",
        error.OutOfMemory => "did not fit in memory",
    };
}

/// A dropped file's `file://` URL as a path; null for anything else.
pub fn pathFromUrl(a: std.mem.Allocator, url: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, url, "file://")) return null;
    var rest = url["file://".len..];
    if (std.mem.startsWith(u8, rest, "localhost")) rest = rest["localhost".len..];
    const out = a.dupe(u8, rest) catch return null;
    return std.Uri.percentDecodeInPlace(out);
}

test "text, pictures and the rest" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("", (try of(a, "a.txt", "héllo")).mime);
    const png = try of(a, "x", "\x89PNG\r\n\x1a\nrest");
    try std.testing.expectEqualStrings("image/png", png.mime);
    try std.testing.expectError(error.NotSupported, of(a, "b", "\x00\x01"));
    try std.testing.expectEqualStrings("/tmp/a b.txt", pathFromUrl(a, "file:///tmp/a%20b.txt").?);
    try std.testing.expect(pathFromUrl(a, "https://x") == null);
}
