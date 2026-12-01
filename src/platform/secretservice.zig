//! The freedesktop Secret Service through libsecret, loaded at run time.
const std = @import("std");
const Error = @import("../core/secrets.zig").Error;

const Attribute = extern struct { name: ?[*:0]const u8 = null, type: c_int = 0 };
const Schema = extern struct {
    name: [*:0]const u8,
    flags: c_int = 0,
    attributes: [32]Attribute,
    reserved: c_int = 0,
    reserved_ptr: [7]?*anyopaque = @splat(null),
};
const GError = extern struct { domain: u32, code: c_int, message: [*:0]const u8 };

const schema: Schema = .{ .name = "dev.clover.app", .attributes = blk: {
    var a: [32]Attribute = @splat(.{});
    a[0] = .{ .name = "service" };
    a[1] = .{ .name = "account" };
    break :blk a;
} };

const Store = *const fn (*const Schema, ?[*:0]const u8, [*:0]const u8, [*:0]const u8, ?*anyopaque, *?*GError, ...) callconv(.c) c_int;
const Lookup = *const fn (*const Schema, ?*anyopaque, *?*GError, ...) callconv(.c) ?[*:0]u8;
const Clear = *const fn (*const Schema, ?*anyopaque, *?*GError, ...) callconv(.c) c_int;
const Free = *const fn (?[*:0]u8) callconv(.c) void;
const ErrorFree = *const fn (*GError) callconv(.c) void;

const Api = struct { store: Store, lookup: Lookup, clear: Clear, free: Free, error_free: ErrorFree };

fn load() Error!Api {
    var lib = std.DynLib.open("libsecret-1.so.0") catch return error.SecretStoreUnavailable;
    var glib = std.DynLib.open("libglib-2.0.so.0") catch return error.SecretStoreUnavailable;
    return .{
        .store = lib.lookup(Store, "secret_password_store_sync") orelse return error.SecretStoreUnavailable,
        .lookup = lib.lookup(Lookup, "secret_password_lookup_sync") orelse return error.SecretStoreUnavailable,
        .clear = lib.lookup(Clear, "secret_password_clear_sync") orelse return error.SecretStoreUnavailable,
        .free = lib.lookup(Free, "secret_password_free") orelse return error.SecretStoreUnavailable,
        .error_free = glib.lookup(ErrorFree, "g_error_free") orelse return error.SecretStoreUnavailable,
    };
}

const end: ?*anyopaque = null;

pub fn get(gpa: std.mem.Allocator, service: []const u8, account: []const u8) Error!?[]u8 {
    const api = try load();
    const s = try gpa.dupeSentinel(u8, service, 0);
    defer gpa.free(s);
    const a = try gpa.dupeSentinel(u8, account, 0);
    defer gpa.free(a);
    var err: ?*GError = null;
    const found = api.lookup(&schema, null, &err, @as([*:0]const u8, "service"), s.ptr, @as([*:0]const u8, "account"), a.ptr, end);
    if (err) |e| {
        api.error_free(e);
        return error.SecretStoreUnavailable;
    }
    const value = found orelse return null;
    defer api.free(value);
    return try gpa.dupe(u8, std.mem.span(value));
}

pub fn set(gpa: std.mem.Allocator, service: []const u8, account: []const u8, secret: []const u8) Error!void {
    const api = try load();
    const s = try gpa.dupeSentinel(u8, service, 0);
    defer gpa.free(s);
    const a = try gpa.dupeSentinel(u8, account, 0);
    defer gpa.free(a);
    const v = try gpa.dupeSentinel(u8, secret, 0);
    defer {
        std.crypto.secureZero(u8, v);
        gpa.free(v);
    }
    var err: ?*GError = null;
    const ok = api.store(&schema, null, "Clover credential", v.ptr, null, &err, @as([*:0]const u8, "service"), s.ptr, @as([*:0]const u8, "account"), a.ptr, end);
    if (err) |e| {
        api.error_free(e);
        return error.SecretStoreUnavailable;
    }
    if (ok == 0) return error.SecretStoreFailed;
}

pub fn delete(gpa: std.mem.Allocator, service: []const u8, account: []const u8) Error!void {
    const api = try load();
    const s = try gpa.dupeSentinel(u8, service, 0);
    defer gpa.free(s);
    const a = try gpa.dupeSentinel(u8, account, 0);
    defer gpa.free(a);
    var err: ?*GError = null;
    _ = api.clear(&schema, null, &err, @as([*:0]const u8, "service"), s.ptr, @as([*:0]const u8, "account"), a.ptr, end);
    if (err) |e| {
        api.error_free(e);
        return error.SecretStoreFailed;
    }
}
