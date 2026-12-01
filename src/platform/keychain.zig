//! macOS Keychain generic passwords through Security.framework.
const std = @import("std");
const Error = @import("../core/secrets.zig").Error;

const Ref = ?*const anyopaque;
extern "c" const kSecClass: Ref;
extern "c" const kSecClassGenericPassword: Ref;
extern "c" const kSecAttrService: Ref;
extern "c" const kSecAttrAccount: Ref;
extern "c" const kSecValueData: Ref;
extern "c" const kSecReturnData: Ref;
extern "c" const kSecMatchLimit: Ref;
extern "c" const kSecMatchLimitOne: Ref;
extern "c" const kCFBooleanTrue: Ref;
const Callbacks = opaque {};
extern "c" const kCFTypeDictionaryKeyCallBacks: Callbacks;
extern "c" const kCFTypeDictionaryValueCallBacks: Callbacks;
extern "c" fn CFStringCreateWithBytes(a: Ref, bytes: [*]const u8, len: isize, encoding: u32, external: u8) Ref;
extern "c" fn CFDataCreate(a: Ref, bytes: [*]const u8, len: isize) Ref;
extern "c" fn CFDataGetBytePtr(d: Ref) [*]const u8;
extern "c" fn CFDataGetLength(d: Ref) isize;
extern "c" fn CFDictionaryCreate(a: Ref, keys: [*]const Ref, values: [*]const Ref, n: isize, kc: *const Callbacks, vc: *const Callbacks) Ref;
extern "c" fn CFRelease(r: Ref) void;
extern "c" fn SecItemAdd(attrs: Ref, result: ?*Ref) i32;
extern "c" fn SecItemCopyMatching(query: Ref, result: *Ref) i32;
extern "c" fn SecItemUpdate(query: Ref, attrs: Ref) i32;
extern "c" fn SecItemDelete(query: Ref) i32;

const errSecSuccess = 0;
const errSecItemNotFound = -25300;
const errSecNotAvailable = -25291;
const errSecInteractionNotAllowed = -25308;

fn str(s: []const u8) Error!Ref {
    return CFStringCreateWithBytes(null, s.ptr, @intCast(s.len), 0x08000100, 0) orelse error.OutOfMemory;
}

fn dict(keys: []const Ref, values: []const Ref) Error!Ref {
    return CFDictionaryCreate(null, keys.ptr, values.ptr, @intCast(keys.len), &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse error.OutOfMemory;
}

fn fail(status: i32) Error {
    return switch (status) {
        errSecNotAvailable, errSecInteractionNotAllowed => error.SecretStoreUnavailable,
        else => error.SecretStoreFailed,
    };
}

pub fn get(gpa: std.mem.Allocator, service: []const u8, account: []const u8) Error!?[]u8 {
    const s = try str(service);
    defer CFRelease(s);
    const a = try str(account);
    defer CFRelease(a);
    const q = try dict(
        &.{ kSecClass, kSecAttrService, kSecAttrAccount, kSecReturnData, kSecMatchLimit },
        &.{ kSecClassGenericPassword, s, a, kCFBooleanTrue, kSecMatchLimitOne },
    );
    defer CFRelease(q);
    var out: Ref = null;
    const status = SecItemCopyMatching(q, &out);
    if (status == errSecItemNotFound) return null;
    if (status != errSecSuccess) return fail(status);
    defer CFRelease(out);
    const len: usize = @intCast(CFDataGetLength(out));
    return try gpa.dupe(u8, CFDataGetBytePtr(out)[0..len]);
}

pub fn set(_: std.mem.Allocator, service: []const u8, account: []const u8, secret: []const u8) Error!void {
    const s = try str(service);
    defer CFRelease(s);
    const a = try str(account);
    defer CFRelease(a);
    const data = CFDataCreate(null, secret.ptr, @intCast(secret.len)) orelse return error.OutOfMemory;
    defer CFRelease(data);
    const q = try dict(&.{ kSecClass, kSecAttrService, kSecAttrAccount }, &.{ kSecClassGenericPassword, s, a });
    defer CFRelease(q);
    const change = try dict(&.{kSecValueData}, &.{data});
    defer CFRelease(change);
    var status = SecItemUpdate(q, change);
    if (status == errSecItemNotFound) {
        const add = try dict(&.{ kSecClass, kSecAttrService, kSecAttrAccount, kSecValueData }, &.{ kSecClassGenericPassword, s, a, data });
        defer CFRelease(add);
        status = SecItemAdd(add, null);
    }
    if (status != errSecSuccess) return fail(status);
}

pub fn delete(_: std.mem.Allocator, service: []const u8, account: []const u8) Error!void {
    const s = try str(service);
    defer CFRelease(s);
    const a = try str(account);
    defer CFRelease(a);
    const q = try dict(&.{ kSecClass, kSecAttrService, kSecAttrAccount }, &.{ kSecClassGenericPassword, s, a });
    defer CFRelease(q);
    const status = SecItemDelete(q);
    if (status != errSecSuccess and status != errSecItemNotFound) return fail(status);
}
