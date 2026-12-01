//! Credentials live only in the operating system's store: Keychain,
//! Credential Manager, or the Secret Service. There is no file fallback:
//! if the store cannot be used, the error says so.
const std = @import("std");
const builtin = @import("builtin");

const impl = switch (builtin.os.tag) {
    .macos => @import("../platform/keychain.zig"),
    .windows => @import("../platform/credman.zig"),
    else => @import("../platform/secretservice.zig"),
};

pub const Error = error{ SecretStoreUnavailable, SecretStoreFailed, SecretTooLarge, OutOfMemory };

pub const service = "dev.clover.app";

/// The secret kept for `account`, or null. The caller frees it with `wipe`.
pub fn get(gpa: std.mem.Allocator, account: []const u8) Error!?[]u8 {
    return impl.get(gpa, service, account);
}

pub fn set(gpa: std.mem.Allocator, account: []const u8, secret: []const u8) Error!void {
    if (secret.len > 2048) return error.SecretTooLarge;
    return impl.set(gpa, service, account, secret);
}

pub fn delete(gpa: std.mem.Allocator, account: []const u8) Error!void {
    return impl.delete(gpa, service, account);
}

/// Zeroes a secret before its memory is returned.
pub fn wipe(gpa: std.mem.Allocator, secret: []u8) void {
    std.crypto.secureZero(u8, secret);
    gpa.free(secret);
}

pub fn explain(e: Error) []const u8 {
    return switch (e) {
        error.SecretStoreUnavailable => if (builtin.os.tag == .linux)
            "No Secret Service is available (install libsecret and unlock a keyring). Clover will not store keys any other way."
        else
            "The system credential store is unavailable. Clover will not store keys any other way.",
        error.SecretStoreFailed => "The system credential store refused the request (is it locked, or access denied?).",
        error.SecretTooLarge => "That value is too long to be an API key or token.",
        error.OutOfMemory => "Out of memory.",
    };
}
