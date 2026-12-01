//! Work done off the main thread that is not a chat turn: asking a provider
//! for its models or account, signing in, trying an MCP server.
const std = @import("std");
const events = @import("chat/events.zig");
const config = @import("core/config.zig");
const registry = @import("core/registry.zig");
const secrets = @import("core/secrets.zig");
const net = @import("core/net.zig");
const util = @import("core/util.zig");
const oauth = @import("core/oauth.zig");
const openai = @import("providers/openai.zig");
const engine = @import("chat/engine.zig");
const cli = @import("cli/cli.zig");
const App = @import("app.zig").App;

pub const Result = struct {
    kind: events.TaskKind,
    id: []const u8,
    ok: bool,
    text: []const u8,
};

/// The last word from each kind of task, shown where it was asked for.
pub const Status = struct {
    id: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    ok: bool = true,
    running: bool = false,

    pub fn about(s: *const Status, id: []const u8) ?[]const u8 {
        return if (std.mem.eql(u8, s.id.items, id) and s.text.items.len > 0) s.text.items else null;
    }
};

pub const Tasks = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    queue: *events.Queue = undefined,
    active: std.atomic.Value(u32) = .init(0),
    status: std.EnumArray(events.TaskKind, Status) = .initFill(.{}),
    flow: ?*oauth.Flow = null,

    /// Waits for running tasks before the app is torn down.
    pub fn wait(t: *Tasks) void {
        if (t.flow) |f| f.cancel();
        while (t.active.load(.acquire) > 0) std.Io.sleep(t.io, .fromMilliseconds(10), .awake) catch break;
        var it = t.status.iterator();
        while (it.next()) |e| {
            e.value.id.deinit(t.gpa);
            e.value.text.deinit(t.gpa);
        }
    }

    fn begin(t: *Tasks, kind: events.TaskKind, id: []const u8, text: []const u8) bool {
        const s = t.status.getPtr(kind);
        if (s.running) return false;
        s.running = true;
        s.ok = true;
        s.id.clearRetainingCapacity();
        s.id.appendSlice(t.gpa, id) catch {};
        s.text.clearRetainingCapacity();
        s.text.appendSlice(t.gpa, text) catch {};
        _ = t.active.fetchAdd(1, .acq_rel);
        return true;
    }

    fn finish(t: *Tasks, kind: events.TaskKind, id: []const u8, ok: bool, text: []const u8) void {
        t.queue.push(.{ .task = .{ .kind = kind, .id = id, .ok = ok, .text = text } });
        _ = t.active.fetchSub(1, .acq_rel);
    }

    fn abandon(t: *Tasks, kind: events.TaskKind) void {
        t.status.getPtr(kind).running = false;
        _ = t.active.fetchSub(1, .acq_rel);
    }

    /// On the main thread, a task's result.
    pub fn apply(t: *Tasks, app: *App, r: anytype) void {
        const s = t.status.getPtr(r.kind);
        s.running = false;
        s.ok = r.ok;
        s.id.clearRetainingCapacity();
        s.id.appendSlice(t.gpa, r.id) catch {};
        s.text.clearRetainingCapacity();
        s.text.appendSlice(t.gpa, r.text) catch {};
        if (r.kind == .sign_in) {
            if (t.flow) |f| {
                f.deinit();
                t.gpa.destroy(f);
                t.flow = null;
            }
            if (r.ok) {
                app.rememberKey("openrouter", true);
                app.route.reset("openrouter");
                app.enableProvider("openrouter", true);
                if (registry.find(app.cfg.value, "openrouter")) |p| t.discover(app, p);
            }
        }
    }

    const Fetch = struct {
        t: *Tasks,
        app: *App,
        arena: std.heap.ArenaAllocator,
        id: []const u8,
        base: []const u8,
        keyless: bool,
        refusal: []const u8 = "refused",
    };

    fn spawnFetch(t: *Tasks, app: *App, p: registry.Provider, kind: events.TaskKind, comptime run: fn (*Fetch) void) void {
        if (!t.begin(kind, p.id, "Asking…")) return;
        const f = t.gpa.create(Fetch) catch return t.abandon(kind);
        f.* = .{ .t = t, .app = app, .arena = .init(t.gpa), .id = "", .base = "", .keyless = p.keyless };
        const a = f.arena.allocator();
        const ready = blk: {
            f.id = a.dupe(u8, p.id) catch break :blk false;
            f.base = a.dupe(u8, p.base_url) catch break :blk false;
            const thread = std.Thread.spawn(.{}, run, .{f}) catch break :blk false;
            thread.detach();
            break :blk true;
        };
        if (!ready) {
            f.arena.deinit();
            t.gpa.destroy(f);
            t.abandon(kind);
        }
    }

    /// A signed GET against the provider.
    fn get(f: *Fetch, path: []const u8) !net.Response {
        const a = f.arena.allocator();
        var account_buf: [128]u8 = undefined;
        const key = secrets.get(a, registry.secretAccount(&account_buf, f.id)) catch |e| if (f.keyless) null else return e;
        defer if (key) |k| secrets.wipe(a, k);
        var headers: [1]net.Header = undefined;
        var bearer: []u8 = &.{};
        defer std.crypto.secureZero(u8, bearer);
        if (key) |k| {
            bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{k});
            headers[0] = .{ .name = "Authorization", .value = bearer };
        }
        const url = try std.fmt.allocPrint(a, "{s}{s}", .{ f.base, path });
        return net.fetch(a, .{ .url = url, .headers = headers[0..if (key != null) 1 else 0], .idle_timeout = 30 }, 4 << 20);
    }

    fn done(f: *Fetch, kind: events.TaskKind, ok: bool, text: []const u8) void {
        const t = f.t;
        t.finish(kind, f.id, ok, text);
        f.arena.deinit();
        t.gpa.destroy(f);
    }

    pub fn discover(t: *Tasks, app: *App, p: registry.Provider) void {
        if (p.cli == .none) return t.spawnFetch(app, p, .discover, discoverRun);
        // The program's path goes where the address would.
        var agent = p;
        agent.base_url = app.program(p);
        if (agent.base_url.len == 0) return;
        switch (p.cli) {
            .none => {},
            inline else => |kind| t.spawnFetch(app, agent, .discover, agentModels(kind)),
        }
    }

    fn agentModels(comptime kind: cli.Cli) fn (*Fetch) void {
        return struct {
            fn run(f: *Fetch) void {
                const a = f.arena.allocator();
                const ids = cli.models(a, f.t.io, f.app.environ, kind, f.base, std.fs.path.join(a, &.{ f.app.root.path, "agent-config" }) catch "") catch |e| return done(f, .discover, false, engine.describe(e));
                const list = a.alloc(registry.Found, ids.len) catch return done(f, .discover, false, "out of memory");
                for (ids, list) |id, *m| m.* = .{ .id = id };
                registry.saveDiscovered(a, f.app.root, f.id, list, util.nowSec(f.t.io)) catch |e| return done(f, .discover, false, @errorName(e));
                done(f, .discover, true, std.fmt.allocPrint(a, "{d} models listed", .{ids.len}) catch "listed");
            }
        }.run;
    }

    fn discoverRun(f: *Fetch) void {
        var buf: [300]u8 = undefined;
        const n = listModels(f) catch |e| return done(f, .discover, false, switch (e) {
            error.Refused => f.refusal,
            error.NoModels, error.SyntaxError, error.UnexpectedEndOfInput => "The model list was not understood.",
            else => engine.describe(e),
        });
        done(f, .discover, true, std.fmt.bufPrint(&buf, "{d} models listed", .{n}) catch "listed");
    }

    /// Asks the provider for its models and keeps the answer.
    fn listModels(f: *Fetch) !usize {
        const a = f.arena.allocator();
        const r = try get(f, "/models");
        if (r.status != 200) {
            f.refusal = std.fmt.allocPrint(a, "HTTP {d}: {s}", .{ r.status, openai.errorMessage(a, r.body) }) catch "refused";
            return error.Refused;
        }
        const list = try openai.modelList(a, r.body);
        if (list.len == 0) return error.NoModels;
        try registry.saveDiscovered(a, f.app.root, f.id, list, util.nowSec(f.t.io));
        return list.len;
    }

    const Stale = struct {
        t: *Tasks,
        app: *App,
        arena: std.heap.ArenaAllocator,
        providers: std.ArrayList(registry.Provider) = .empty,

        /// One at a time, in the background; a failure is tried again later.
        fn run(s: *Stale) void {
            for (s.providers.items) |p| {
                var f: Fetch = .{ .t = s.t, .app = s.app, .arena = .init(s.t.gpa), .id = p.id, .base = p.base_url, .keyless = p.keyless };
                defer f.arena.deinit();
                _ = listModels(&f) catch {};
            }
            s.t.finish(.refresh, "", true, "");
            s.drop();
        }

        fn drop(s: *Stale) void {
            const gpa = s.t.gpa;
            s.arena.deinit();
            gpa.destroy(s);
        }
    };

    /// Asks again for the lists of connected providers that are a day old.
    pub fn refresh(t: *Tasks, app: *App) void {
        if (t.status.getPtr(.refresh).running) return;
        const s = t.gpa.create(Stale) catch return;
        s.* = .{ .t = t, .app = app, .arena = .init(t.gpa) };
        const a = s.arena.allocator();
        const now = util.nowSec(t.io);
        for (app.cfg.value.providers) |setting| {
            const p = registry.find(app.cfg.value, setting.id) orelse continue;
            if (p.cli != .none or !app.connected(p) or !registry.stale(a, app.root, p.id, now)) continue;
            var copy = p;
            copy.id = a.dupe(u8, p.id) catch continue;
            copy.base_url = a.dupe(u8, p.base_url) catch continue;
            s.providers.append(a, copy) catch continue;
        }
        if (s.providers.items.len == 0 or !t.begin(.refresh, "", "")) return s.drop();
        const thread = std.Thread.spawn(.{}, Stale.run, .{s}) catch {
            t.abandon(.refresh);
            return s.drop();
        };
        thread.detach();
    }

    /// OpenRouter reports the key's own usage; others have no such endpoint.
    pub fn account(t: *Tasks, app: *App, p: registry.Provider) void {
        t.spawnFetch(app, p, .account, accountRun);
    }

    fn accountRun(f: *Fetch) void {
        const a = f.arena.allocator();
        const r = get(f, "/key") catch |e| return done(f, .account, false, engine.describe(e));
        if (r.status != 200) return done(f, .account, false, std.fmt.allocPrint(a, "HTTP {d}: {s}", .{ r.status, openai.errorMessage(a, r.body) }) catch "refused");
        const text = accountText(a, r.body) catch return done(f, .account, false, "The account answer was not understood.");
        var q = f.app.ledger.quota(f.id) orelse @import("core/usage.zig").Quota{ .provider = f.id };
        q.account = text;
        q.seen = util.nowSec(f.t.io);
        f.app.ledger.setQuota(q) catch {};
        done(f, .account, true, text);
    }

    pub fn probe(t: *Tasks, app: *App, server: config.McpServer) void {
        if (!t.begin(.probe, server.name, "Connecting…")) return;
        const P = struct {
            t: *Tasks,
            app: *App,
            arena: std.heap.ArenaAllocator,
            server: config.McpServer,

            fn run(p: *@This()) void {
                const a = p.arena.allocator();
                var ok = false;
                var text: []const u8 = "";
                if (p.app.pool.get(p.server)) |client| {
                    ok = true;
                    var out: std.ArrayList(u8) = .empty;
                    out.print(a, "{d} tools", .{client.tools.len}) catch {};
                    for (client.tools, 0..) |tool, i| {
                        out.print(a, "{s}{s}", .{ if (i == 0) ": " else ", ", tool.name }) catch break;
                        if (out.items.len > 400) break;
                    }
                    text = out.items;
                } else |e| text = engine.describe(e);
                const t2 = p.t;
                t2.finish(.probe, p.server.name, ok, text);
                p.arena.deinit();
                t2.gpa.destroy(p);
            }
        };
        const p = t.gpa.create(P) catch return t.abandon(.probe);
        p.* = .{ .t = t, .app = app, .arena = .init(t.gpa), .server = undefined };
        const ready = blk: {
            p.server = events.dupe(p.arena.allocator(), server) catch break :blk false;
            const thread = std.Thread.spawn(.{}, P.run, .{p}) catch break :blk false;
            thread.detach();
            break :blk true;
        };
        if (!ready) {
            p.arena.deinit();
            t.gpa.destroy(p);
            t.abandon(.probe);
        }
    }

    /// Starts OpenRouter's browser sign-in and returns the page to open.
    pub fn signIn(t: *Tasks, arena: std.mem.Allocator) ![]const u8 {
        if (t.flow != null) return error.Busy;
        const flow = try t.gpa.create(oauth.Flow);
        errdefer t.gpa.destroy(flow);
        flow.* = try oauth.Flow.start(t.io);
        errdefer flow.deinit();
        const url = try flow.url(arena);
        if (!t.begin(.sign_in, "openrouter", "Waiting for the browser…")) return error.Busy;
        errdefer t.abandon(.sign_in);
        const thread = try std.Thread.spawn(.{}, signInRun, .{ t, flow });
        thread.detach();
        t.flow = flow;
        return url;
    }

    pub fn cancelSignIn(t: *Tasks) void {
        if (t.flow) |f| f.cancel();
    }

    fn signInRun(t: *Tasks, flow: *oauth.Flow) void {
        var arena: std.heap.ArenaAllocator = .init(t.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const code = flow.wait(a) catch |e| return t.finish(.sign_in, "openrouter", false, if (e == error.Cancelled) "Sign-in cancelled." else @errorName(e));
        const key = flow.exchange(a, code) catch |e| return t.finish(.sign_in, "openrouter", false, engine.describe(e));
        defer secrets.wipe(a, key);
        var account_buf: [64]u8 = undefined;
        secrets.set(a, registry.secretAccount(&account_buf, "openrouter"), key) catch |e| return t.finish(.sign_in, "openrouter", false, secrets.explain(e));
        t.finish(.sign_in, "openrouter", true, "Signed in. The key is in the system's credential store.");
    }
};

/// `GET /api/v1/key`: what OpenRouter says this key has used.
fn accountText(a: std.mem.Allocator, body: []const u8) ![]const u8 {
    const D = struct {
        usage_daily: ?f64 = null,
        usage: ?f64 = null,
        limit_remaining: ?f64 = null,
        is_free_tier: ?bool = null,
    };
    const v = try util.fromJson(struct { data: D }, a, body);
    var out: std.ArrayList(u8) = .empty;
    if (v.data.is_free_tier) |free| try out.appendSlice(a, if (free) "free tier" else "paid account");
    if (v.data.usage_daily) |u| try out.print(a, ", ${d:.4} today", .{u});
    if (v.data.usage) |u| try out.print(a, ", ${d:.4} in all", .{u});
    if (v.data.limit_remaining) |u| try out.print(a, ", ${d:.4} credit limit left", .{u});
    return std.mem.trimStart(u8, out.items, ", ");
}

test "account answer" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = try accountText(arena.allocator(), "{\"data\":{\"is_free_tier\":true,\"usage\":0,\"limit_remaining\":null}}");
    try std.testing.expectEqualStrings("free tier, $0.0000 in all", t);
}
