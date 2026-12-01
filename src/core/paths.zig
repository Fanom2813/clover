//! Where Clover keeps its files. `CLOVER_HOME` overrides (tests, portable use).
const std = @import("std");
const builtin = @import("builtin");

pub fn dataDir(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (env.get("CLOVER_HOME")) |p| return gpa.dupe(u8, p);
    switch (builtin.os.tag) {
        .macos => {
            const home = env.get("HOME") orelse return error.NoHome;
            return std.fs.path.join(gpa, &.{ home, "Library", "Application Support", "Clover" });
        },
        .windows => {
            const base = env.get("APPDATA") orelse return error.NoHome;
            return std.fs.path.join(gpa, &.{ base, "Clover" });
        },
        else => {
            if (env.get("XDG_DATA_HOME")) |x| if (x.len > 0) return std.fs.path.join(gpa, &.{ x, "clover" });
            const home = env.get("HOME") orelse return error.NoHome;
            return std.fs.path.join(gpa, &.{ home, ".local", "share", "clover" });
        },
    }
}
