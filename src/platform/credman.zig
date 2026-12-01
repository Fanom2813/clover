//! Windows Credential Manager generic credentials.
const std = @import("std");
const Error = @import("../core/secrets.zig").Error;

const FileTime = extern struct { low: u32, high: u32 };
const Credential = extern struct {
    flags: u32 = 0,
    type: u32,
    target_name: [*:0]const u16,
    comment: ?[*:0]const u16 = null,
    last_written: FileTime = .{ .low = 0, .high = 0 },
    blob_size: u32,
    blob: ?[*]const u8,
    persist: u32,
    attribute_count: u32 = 0,
    attributes: ?*anyopaque = null,
    target_alias: ?[*:0]const u16 = null,
    user_name: ?[*:0]const u16 = null,
};
extern "advapi32" fn CredWriteW(c: *const Credential, flags: u32) callconv(.winapi) i32;
extern "advapi32" fn CredReadW(name: [*:0]const u16, kind: u32, flags: u32, out: *?*Credential) callconv(.winapi) i32;
extern "advapi32" fn CredDeleteW(name: [*:0]const u16, kind: u32, flags: u32) callconv(.winapi) i32;
extern "advapi32" fn CredFree(buf: *anyopaque) callconv(.winapi) void;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

const generic = 1;
const local_machine = 2;
const not_found = 1168;
const no_session = 1312;

fn target(gpa: std.mem.Allocator, service: []const u8, account: []const u8) Error![:0]u16 {
    const joined = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ service, account });
    defer gpa.free(joined);
    return std.unicode.utf8ToUtf16LeAllocZ(gpa, joined) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidUtf8 => error.SecretStoreFailed,
    };
}

fn fail() Error {
    return if (GetLastError() == no_session) error.SecretStoreUnavailable else error.SecretStoreFailed;
}

pub fn get(gpa: std.mem.Allocator, service: []const u8, account: []const u8) Error!?[]u8 {
    const name = try target(gpa, service, account);
    defer gpa.free(name);
    var out: ?*Credential = null;
    if (CredReadW(name, generic, 0, &out) == 0)
        return if (GetLastError() == not_found) null else fail();
    const c = out.?;
    defer CredFree(c);
    const blob = c.blob orelse return try gpa.alloc(u8, 0);
    return try gpa.dupe(u8, blob[0..c.blob_size]);
}

pub fn set(gpa: std.mem.Allocator, service: []const u8, account: []const u8, secret: []const u8) Error!void {
    const name = try target(gpa, service, account);
    defer gpa.free(name);
    const c: Credential = .{ .type = generic, .target_name = name, .blob_size = @intCast(secret.len), .blob = secret.ptr, .persist = local_machine };
    if (CredWriteW(&c, 0) == 0) return fail();
}

pub fn delete(gpa: std.mem.Allocator, service: []const u8, account: []const u8) Error!void {
    const name = try target(gpa, service, account);
    defer gpa.free(name);
    if (CredDeleteW(name, generic, 0) == 0 and GetLastError() != not_found) return fail();
}
