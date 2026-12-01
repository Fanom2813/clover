//! The application's state and what can be done to it, apart from how it is
//! drawn. Everything here runs on the main thread.
const std = @import("std");
const ui = @import("nanoui").ui;
const files = @import("core/files.zig");
const config = @import("core/config.zig");
const history = @import("core/history.zig");
const usage = @import("core/usage.zig");
const router = @import("core/router.zig");
const registry = @import("core/registry.zig");
const secrets = @import("core/secrets.zig");
const util = @import("core/util.zig");
const events = @import("chat/events.zig");
const engine = @import("chat/engine.zig");
const tools = @import("chat/tools.zig");
const skills = @import("skills/skills.zig");
const tasks = @import("tasks.zig");

pub const View = enum { chat, providers, usage, mcp, skills, agents, settings };

/// How many of a long conversation's messages are drawn at once.
pub const shown_step = 40;

pub const Approval = struct { server: []u8, tool: []u8, args: []u8 };

pub const Stream = struct {
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    provider: std.ArrayList(u8) = .empty,
    model: std.ArrayList(u8) = .empty,
    notice: std.ArrayList(u8) = .empty,

    fn clear(s: *Stream, gpa: std.mem.Allocator) void {
        s.content.clearAndFree(gpa);
        s.reasoning.clearAndFree(gpa);
        s.notice.clearRetainingCapacity();
        s.provider.clearRetainingCapacity();
        s.model.clearRetainingCapacity();
    }
};

fn replace(gpa: std.mem.Allocator, list: *std.ArrayList(u8), s: []const u8) void {
    list.clearRetainingCapacity();
    list.appendSlice(gpa, s) catch {};
}

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    root: files.Root,
    cfg: config.Store,
    ledger: usage.Ledger,
    route: router.Router,
    pool: tools.Pool,
    queue: events.Queue,
    engine: engine.Engine,
    tasks: tasks.Tasks,

    /// Redraws every window (set by the host; nothing in tests).
    redraw: *const fn (*App) void = noRedraw,
    redraw_ctx: ?*anyopaque = null,

    view: View = .chat,
    sidebar_open: bool = true,

    chats_arena: std.heap.ArenaAllocator,
    chats: []history.Meta = &.{},
    conv: ?history.Conversation = null,
    shown: usize = shown_step,
    /// The conversation the running turn belongs to.
    live_id: [32]u8 = undefined,
    live_len: usize = 0,
    stream: Stream = .{},
    approval: ?Approval = null,
    banner: std.ArrayList(u8) = .empty,

    composer: ui.TextBuffer = .{},
    search: ui.TextBuffer = .{},

    /// Whether each provider's key is in the store, asked once.
    keys: std.StringHashMapUnmanaged(bool) = .empty,
    skills_arena: std.heap.ArenaAllocator,
    skills: []const skills.Skill = &.{},
    /// The model list of the provider on screen, read once.
    models_arena: std.heap.ArenaAllocator,
    models_for: [64]u8 = undefined,
    models_for_len: usize = 0,
    models_list: []const []const u8 = &.{},
    models_listed: bool = false,

    pub fn create(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, dir: []const u8) !*App {
        const a = try gpa.create(App);
        errdefer gpa.destroy(a);
        var root = try files.Root.open(io, dir);
        errdefer root.close();
        var cfg = try config.Store.load(gpa, root);
        errdefer cfg.deinit();
        var ledger = try usage.Ledger.load(gpa, root);
        errdefer ledger.deinit();
        a.* = .{
            .gpa = gpa,
            .io = io,
            .environ = environ,
            .root = root,
            .cfg = cfg,
            .ledger = ledger,
            .route = .{ .gpa = gpa, .io = io },
            .pool = .{ .gpa = gpa, .io = io, .environ = environ },
            .queue = .{ .gpa = gpa, .io = io, .wake = noWake, .wake_ctx = a },
            .engine = undefined,
            .tasks = .{ .gpa = gpa, .io = io },
            .chats_arena = .init(gpa),
            .skills_arena = .init(gpa),
            .models_arena = .init(gpa),
        };
        a.engine = .{ .gpa = gpa, .io = io, .router = &a.route, .ledger = &a.ledger, .pool = &a.pool, .queue = &a.queue };
        a.tasks.queue = &a.queue;
        a.reloadChats();
        a.reloadSkills();
        if (a.cfg.broken) a.setBanner("config.json could not be read; it was saved as config.json.broken and defaults are in use.");
        return a;
    }

    pub fn destroy(a: *App) void {
        a.engine.deinit();
        a.tasks.wait();
        // Whatever the threads still said is dropped.
        var left = a.queue.take();
        for (left.items) |*o| o.arena.deinit();
        left.deinit(a.gpa);
        a.queue.deinit();
        a.pool.deinit();
        a.route.deinit();
        a.ledger.deinit();
        a.cfg.deinit();
        a.clearApproval();
        a.stream.clear(a.gpa);
        a.stream.provider.deinit(a.gpa);
        a.stream.model.deinit(a.gpa);
        a.stream.notice.deinit(a.gpa);
        a.banner.deinit(a.gpa);
        if (a.conv) |*c| c.deinit();
        a.composer.deinit();
        a.search.deinit();
        var it = a.keys.keyIterator();
        while (it.next()) |k| a.gpa.free(k.*);
        a.keys.deinit(a.gpa);
        a.chats_arena.deinit();
        a.skills_arena.deinit();
        a.models_arena.deinit();
        a.root.close();
        a.gpa.destroy(a);
    }

    fn noWake(_: *anyopaque) void {}
    fn noRedraw(_: *App) void {}

    pub fn setBanner(a: *App, text: []const u8) void {
        replace(a.gpa, &a.banner, text);
    }

    pub fn failed(a: *App, what: []const u8, e: anyerror) void {
        var buf: [300]u8 = undefined;
        a.setBanner(std.fmt.bufPrint(&buf, "{s}: {s}", .{ what, engine.describe(e) }) catch what);
    }

    // Conversations.

    pub fn reloadChats(a: *App) void {
        _ = a.chats_arena.reset(.retain_capacity);
        a.chats = history.list(a.chats_arena.allocator(), a.root) catch &.{};
    }

    pub fn newChat(a: *App) void {
        if (a.conv) |*c| c.deinit();
        a.conv = null;
        a.view = .chat;
        a.shown = shown_step;
        a.composer.focus();
    }

    pub fn openChat(a: *App, id: []const u8) void {
        a.view = .chat;
        a.shown = shown_step;
        if (a.conv) |*c| if (std.mem.eql(u8, c.id, id)) return;
        const next = history.Conversation.load(a.gpa, a.root, id) catch |e| return a.failed("Could not open the chat", e);
        if (a.conv) |*c| c.deinit();
        a.conv = next;
    }

    pub fn deleteChat(a: *App, id: []const u8) void {
        if (a.engine.busy() and std.mem.eql(u8, id, a.liveId())) return a.setBanner("Stop the answer before deleting its chat.");
        // `id` may point into what is about to be freed.
        var buf: [64]u8 = undefined;
        const own = buf[0..@min(id.len, buf.len)];
        @memcpy(own, id[0..own.len]);
        if (a.conv) |*c| if (std.mem.eql(u8, c.id, own)) {
            c.deinit();
            a.conv = null;
        };
        history.delete(a.root, own);
        a.reloadChats();
    }

    pub fn liveId(a: *const App) []const u8 {
        return a.live_id[0..a.live_len];
    }

    /// Whether the open conversation is the one being answered.
    pub fn liveHere(a: *App) bool {
        if (!a.engine.busy()) return false;
        const c = a.conv orelse return false;
        return std.mem.eql(u8, c.id, a.liveId());
    }

    // Providers.

    pub fn hasKey(a: *App, id: []const u8) bool {
        if (a.keys.get(id)) |known| return known;
        var buf: [128]u8 = undefined;
        const found = if (secrets.get(a.gpa, registry.secretAccount(&buf, id))) |value| blk: {
            if (value) |v| {
                secrets.wipe(a.gpa, v);
                break :blk true;
            }
            break :blk false;
        } else |e| blk: {
            a.setBanner(secrets.explain(e));
            break :blk false;
        };
        a.rememberKey(id, found);
        return found;
    }

    pub fn rememberKey(a: *App, id: []const u8, present: bool) void {
        if (a.keys.getPtr(id)) |v| {
            v.* = present;
            return;
        }
        const own = a.gpa.dupe(u8, id) catch return;
        a.keys.put(a.gpa, own, present) catch a.gpa.free(own);
    }

    /// Whether rotation may use the provider now: added, on, and with what it
    /// needs to sign requests.
    pub fn connected(a: *App, p: registry.Provider) bool {
        const s = a.cfg.setting(p.id) orelse return false;
        if (!s.enabled) return false;
        return p.keyless or a.hasKey(p.id);
    }

    /// A provider's models: its own list if asked for, else the catalog's.
    pub fn modelsOf(a: *App, p: registry.Provider) []const []const u8 {
        if (std.mem.eql(u8, a.models_for[0..a.models_for_len], p.id)) return a.models_list;
        _ = a.models_arena.reset(.retain_capacity);
        const al = a.models_arena.allocator();
        a.models_listed = registry.discovered(al, a.root, p.id).len > 0;
        a.models_list = registry.models(al, a.root, p) catch &.{};
        a.models_for_len = @min(p.id.len, a.models_for.len);
        @memcpy(a.models_for[0..a.models_for_len], p.id[0..a.models_for_len]);
        return a.models_list;
    }

    pub fn forgetModels(a: *App) void {
        a.models_for_len = 0;
    }

    pub fn connectedCount(a: *App) usize {
        var n: usize = 0;
        for (a.cfg.value.providers) |s| if (registry.find(a.cfg.value, s.id)) |p| {
            if (a.connected(p)) n += 1;
        };
        return n;
    }

    pub fn saveKey(a: *App, id: []const u8, key: []const u8) bool {
        const trimmed = std.mem.trim(u8, key, " \t\r\n");
        if (trimmed.len == 0) return false;
        var buf: [128]u8 = undefined;
        secrets.set(a.gpa, registry.secretAccount(&buf, id), trimmed) catch |e| {
            a.setBanner(secrets.explain(e));
            return false;
        };
        a.rememberKey(id, true);
        a.route.reset(id);
        a.enableProvider(id, true);
        return true;
    }

    pub fn removeKey(a: *App, id: []const u8) void {
        var buf: [128]u8 = undefined;
        secrets.delete(a.gpa, registry.secretAccount(&buf, id)) catch |e| return a.setBanner(secrets.explain(e));
        a.rememberKey(id, false);
        a.route.reset(id);
    }

    pub fn enableProvider(a: *App, id: []const u8, on: bool) void {
        var s = a.cfg.setting(id) orelse config.ProviderSetting{ .id = id };
        s.enabled = on;
        a.cfg.putProvider(s) catch |e| a.failed("Could not save", e);
    }

    /// Ends the MCP connections, unless a turn or a test may be using one.
    /// (A changed server is reconnected on its next use anyway.)
    pub fn closeServers(a: *App) bool {
        if (a.engine.busy() or a.tasks.status.getPtr(.probe).running) return false;
        a.pool.clear();
        return true;
    }

    // Skills.

    pub fn reloadSkills(a: *App) void {
        _ = a.skills_arena.reset(.retain_capacity);
        const al = a.skills_arena.allocator();
        var list: std.ArrayList(skills.Skill) = .empty;
        if (std.fs.path.join(al, &.{ a.root.path, "skills" })) |own| {
            a.root.dir.createDirPath(a.io, "skills") catch {};
            skills.scan(al, a.io, own, &list) catch {};
        } else |_| {}
        if (a.cfg.value.claude_skills) if (a.environ.get("HOME") orelse a.environ.get("USERPROFILE")) |home| {
            if (std.fs.path.join(al, &.{ home, ".claude", "skills" })) |dir| skills.scan(al, a.io, dir, &list) catch {} else |_| {}
        };
        a.skills = list.items;
    }

    pub fn skillEnabled(a: *const App, name: []const u8) bool {
        for (a.cfg.value.disabled_skills) |d| if (std.mem.eql(u8, d, name)) return false;
        return true;
    }

    pub fn agent(a: *const App) ?config.Agent {
        for (a.cfg.value.agents) |g| if (std.mem.eql(u8, g.name, a.cfg.value.agent)) return g;
        return null;
    }

    // Sending.

    /// Sends what is in the composer.
    pub fn send(a: *App) void {
        const typed = std.mem.trim(u8, a.composer.text(), " \t\r\n");
        if (typed.len == 0 or a.engine.busy()) return;
        a.sendText(typed) catch |e| return a.failed("Could not send", e);
        a.composer.clear();
    }

    fn sendText(a: *App, typed: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(a.gpa);
        defer arena.deinit();
        const al = arena.allocator();
        if (a.conv == null) {
            const id = try util.newId(a.io, al);
            a.conv = try history.Conversation.create(a.gpa, a.root, id, history.titleFrom(typed));
        }
        const conv = &a.conv.?;
        try conv.add(a.root, .{ .role = .user, .content = typed, .time = util.nowSec(a.io) });
        a.reloadChats();
        try a.generate(al);
    }

    /// Answers the open conversation as it stands (also: try again).
    pub fn regenerate(a: *App) void {
        if (a.engine.busy()) return;
        const conv = if (a.conv) |*c| c else return;
        var count = conv.messages.items.len;
        while (count > 0 and conv.messages.items[count - 1].role != .user) count -= 1;
        if (count == 0) return;
        conv.truncate(a.root, count) catch |e| return a.failed("Could not rewrite the chat", e);
        var arena: std.heap.ArenaAllocator = .init(a.gpa);
        defer arena.deinit();
        a.generate(arena.allocator()) catch |e| a.failed("Could not send", e);
    }

    /// What the next turn would be sent to, in rotation order.
    pub fn plan(a: *App, al: std.mem.Allocator, endpoints: *std.ArrayList(engine.Endpoint), candidates: *std.ArrayList(router.Candidate)) !void {
        const cfg = a.cfg.value;
        var pin_provider = cfg.pin_provider;
        var pin_model = cfg.pin_model;
        if (a.agent()) |g| if (g.provider.len > 0) {
            pin_provider = g.provider;
            pin_model = g.model;
        };
        for (cfg.providers) |s| {
            if (pin_provider.len > 0 and !std.mem.eql(u8, s.id, pin_provider)) continue;
            const p = registry.find(cfg, s.id) orelse continue;
            if (!a.connected(p)) continue;
            try endpoints.append(al, .{ .id = p.id, .name = p.name, .base_url = p.base_url, .keyless = p.keyless });
            try registry.candidates(al, a.root, p, if (pin_model.len > 0 and pin_provider.len > 0) pin_model else s.model, candidates);
        }
    }

    fn generate(a: *App, al: std.mem.Allocator) !void {
        const conv = &a.conv.?;
        var endpoints: std.ArrayList(engine.Endpoint) = .empty;
        var candidates: std.ArrayList(router.Candidate) = .empty;
        try a.plan(al, &endpoints, &candidates);

        const chosen = a.agent();
        var system: std.ArrayList(u8) = .empty;
        if (chosen) |g| try system.appendSlice(al, g.prompt);

        var offered: std.ArrayList(skills.Skill) = .empty;
        var servers: std.ArrayList(config.McpServer) = .empty;
        const use_tools = if (chosen) |g| g.use_tools else true;
        for (a.skills) |s| if (a.skillEnabled(s.name)) try offered.append(al, s);
        if (use_tools) for (a.cfg.value.mcp) |m| if (m.enabled) try servers.append(al, m);

        // Skills the agent always has, and one named as `/skill …`.
        var forced: std.ArrayList([]const u8) = .empty;
        if (chosen) |g| try forced.appendSlice(al, g.skills);
        var last = conv.messages.items.len;
        while (last > 0) : (last -= 1) {
            const m = conv.messages.items[last - 1];
            if (m.role != .user) continue;
            if (std.mem.startsWith(u8, m.content, "/")) {
                const end = std.mem.indexOfAny(u8, m.content, " \n") orelse m.content.len;
                try forced.append(al, m.content[1..end]);
            }
            break;
        }
        for (forced.items) |name| for (offered.items) |s| if (std.mem.eql(u8, s.name, name)) {
            const body = skills.read(al, a.io, s, "") catch continue;
            try system.print(al, "\n\n# Skill: {s}\n{s}", .{ s.name, body });
        };
        if (offered.items.len > 0 and use_tools) {
            try system.appendSlice(al, "\n\nSkills you can load with the use_skill tool when a task calls for one:");
            for (offered.items) |s| try system.print(al, "\n- {s}: {s}", .{ s.name, util.clip(s.description, 200) });
        }

        a.stream.clear(a.gpa);
        a.banner.clearRetainingCapacity();
        a.live_len = @min(conv.id.len, a.live_id.len);
        @memcpy(a.live_id[0..a.live_len], conv.id[0..a.live_len]);
        try a.engine.start(.{
            .endpoints = endpoints.items,
            .candidates = candidates.items,
            .round_robin = a.cfg.value.strategy == .round_robin,
            .system = std.mem.trim(u8, system.items, "\n"),
            .messages = conv.messages.items,
            .mcp = servers.items,
            .skills = if (use_tools) offered.items else &.{},
        });
    }

    pub fn stop(a: *App) void {
        a.clearApproval();
        a.engine.stop();
    }

    pub fn decide(a: *App, d: engine.Decision) void {
        a.clearApproval();
        a.engine.decide(d);
    }

    fn clearApproval(a: *App) void {
        if (a.approval) |p| {
            a.gpa.free(p.server);
            a.gpa.free(p.tool);
            a.gpa.free(p.args);
        }
        a.approval = null;
    }

    /// Adds a finished message to the conversation the turn belongs to.
    fn keep(a: *App, m: history.Message) !void {
        if (a.conv) |*c| if (std.mem.eql(u8, c.id, a.liveId())) return c.add(a.root, m);
        var other = try history.Conversation.load(a.gpa, a.root, a.liveId());
        defer other.deinit();
        try other.add(a.root, m);
    }

    /// Applies what the other threads reported. True if anything changed.
    pub fn drain(a: *App) bool {
        var batch = a.queue.take();
        defer batch.deinit(a.gpa);
        for (batch.items) |*o| {
            defer o.arena.deinit();
            switch (o.event) {
                .started => |s| {
                    replace(a.gpa, &a.stream.provider, s.provider);
                    replace(a.gpa, &a.stream.model, s.model);
                    a.stream.content.clearRetainingCapacity();
                    a.stream.reasoning.clearRetainingCapacity();
                },
                .content => |t| a.stream.content.appendSlice(a.gpa, t) catch {},
                .reasoning => |t| a.stream.reasoning.appendSlice(a.gpa, t) catch {},
                .notice => |t| replace(a.gpa, &a.stream.notice, t),
                .approval => |p| {
                    a.clearApproval();
                    const server = a.gpa.dupe(u8, p.server) catch continue;
                    const tool = a.gpa.dupe(u8, p.tool) catch continue;
                    const args = a.gpa.dupe(u8, p.args) catch continue;
                    a.approval = .{ .server = server, .tool = tool, .args = args };
                },
                .message => |m| {
                    a.keep(m) catch |e| a.failed("Could not save the answer", e);
                    if (m.role == .assistant) {
                        a.stream.content.clearRetainingCapacity();
                        a.stream.reasoning.clearRetainingCapacity();
                    }
                },
                .done => |d| {
                    if (d.err.len > 0) a.setBanner(d.err);
                    a.stream.clear(a.gpa);
                    a.clearApproval();
                    a.reloadChats();
                },
                .task => |t| {
                    a.forgetModels();
                    a.tasks.apply(a, t);
                },
            }
        }
        return batch.items.len > 0;
    }
};
