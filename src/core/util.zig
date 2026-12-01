//! Small shared helpers: time, ids, bounded strings, JSON.
const std = @import("std");

pub fn nowSec(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
}

pub fn nowMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

/// A random 16-hex-digit id.
pub fn newId(io: std.Io, gpa: std.mem.Allocator) ![]u8 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return gpa.dupe(u8, &hex);
}

/// Rough token estimate for providers that report none. Always shown as an
/// estimate: about four bytes of English text to a token.
pub fn estimateTokens(bytes: usize) u64 {
    return (bytes + 3) / 4;
}

/// `s` cut to at most `max` bytes without splitting a UTF-8 sequence.
pub fn clip(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

/// A name usable as a file or tool name: letters, digits, `-`, `_`.
pub fn isSafeName(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
    return true;
}

pub fn toJson(gpa: std.mem.Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(gpa, value, .{ .emit_null_optional_fields = false });
}

pub fn fromJson(comptime T: type, arena: std.mem.Allocator, bytes: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

test "clip keeps UTF-8 whole" {
    try std.testing.expectEqualStrings("a", clip("a€", 2));
    try std.testing.expectEqualStrings("a€", clip("a€", 4));
    try std.testing.expect(isSafeName("a_b-1") and !isSafeName("../x") and !isSafeName(""));
}

/// The POSIX `struct tm` (macOS and glibc lay it out alike), for its offset.
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(t: *const c_long, out: *Tm) ?*Tm;

/// The local time zone's offset from UTC at `when` (seconds), or 0 where
/// it cannot be asked.
pub fn utcOffset(when: i64) i64 {
    if (@import("builtin").os.tag == .windows) return 0;
    const t: c_long = @intCast(when);
    var tm: Tm = undefined;
    return if (localtime_r(&t, &tm) != null) tm.gmtoff else 0;
}

/// Whole local days from `then` to `now` (0: the same day, 1: yesterday).
pub fn daysBetween(then: i64, now: i64) i64 {
    const off = utcOffset(now);
    return @divFloor(now + off, 86400) - @divFloor(then + off, 86400);
}

test "days between counts calendar days, not 24-hour spans" {
    try std.testing.expectEqual(0, daysBetween(1000, 1000));
    try std.testing.expect(daysBetween(0, 86400 * 3) >= 2);
}
