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
const attach = @import("core/attach.zig");
const Speech = @import("speech/speech.zig").Speech;
const tasks = @import("tasks.zig");
const Shells = @import("agent/shells.zig").Shells;
const cli = @import("cli/cli.zig");
const Keeper = @import("cli/keeper.zig").Keeper;

pub const View = enum { chat, providers, usage, mcp, skills, agents, settings, voice, about };

/// How many of a long conversation's messages are drawn at once.
pub const shown_step = 40;

pub const Approval = struct { title: []u8, detail: []u8 };

pub const Stream = struct {
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    provider: std.ArrayList(u8) = .empty,
    model: std.ArrayList(u8) = .empty,
    notice: std.ArrayList(u8) = .empty,
    /// What an installed agent has done so far, its strings in `step_arena`.
    steps: std.ArrayList(history.Step) = .empty,
    step_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    /// When the turn began (ms since the epoch), for "Working for 12s".
    started_ms: i64 = 0,

    fn clearSteps(s: *Stream, gpa: std.mem.Allocator) void {
        s.steps.clearAndFree(gpa);
        _ = s.step_arena.reset(.free_all);
    }

    /// Adds a step, or brings the one with its id up to date.
    fn step(s: *Stream, gpa: std.mem.Allocator, st: history.Step) !void {
        const copy = try events.dupe(s.step_arena.allocator(), st);
        for (s.steps.items) |*old| if (st.id.len > 0 and std.mem.eql(u8, old.id, st.id)) {
            old.* = copy;
            return;
        };
        try s.steps.append(gpa, copy);
    }

    fn clear(s: *Stream, gpa: std.mem.Allocator) void {
        s.clearSteps(gpa);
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

/// From a speech thread: the interface has something to pick up.
fn speechWake(p: *anyopaque) void {
    const a: *App = @ptrCast(@alignCast(p));
    a.queue.wake(a.queue.wake_ctx);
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
    shells: Shells,
    agents: Keeper,
    tasks: tasks.Tasks,

    /// Redraws every window (set by the host; nothing in tests).
    redraw: *const fn (*App) void = noRedraw,
    redraw_ctx: ?*anyopaque = null,

    view: View = .chat,
    sidebar_open: bool = true,

    chats_arena: std.heap.ArenaAllocator,
    chat_rows: std.ArrayList(history.Meta) = .empty,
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
    /// What was typed and not sent in the chats not on screen, by chat id
    /// ("" is a new chat). Kept until Clover quits.
    drafts: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Sent once the answer in progress ends, to the chat being answered.
    queued: std.ArrayList(u8) = .empty,
    /// Files waiting to go with the next prompt, in `attach_arena`.
    attached: std.ArrayList(attach.Attachment) = .empty,
    attach_arena: std.heap.ArenaAllocator,
    speech: Speech,
    /// The online voice service's fields on the Settings screen.
    speech_url_field: ui.TextBuffer = .{},
    speech_model_field: ui.TextBuffer = .{},
    speech_key_field: ui.TextBuffer = .{},
    speech_fields_filled: bool = false,
    search: ui.TextBuffer = .{},

    /// Set when running for real: old model lists are asked for again.
    live: bool = false,
    refreshed: i64 = 0,

    /// Where each installed agent's program is, found at start.
    programs: std.EnumArray(cli.Cli, []const u8) = .initFill(""),
    programs_arena: std.heap.ArenaAllocator,

    /// Whether each provider's key is in the store, asked once.
    keys: std.StringHashMapUnmanaged(bool) = .empty,
    skills_arena: std.heap.ArenaAllocator,
    skills: []const skills.Skill = &.{},
    /// The model list of the provider on screen, read once.
    models_arena: std.heap.ArenaAllocator,
    models_for: [64]u8 = undefined,
    models_for_len: usize = 0,
    models_list: []const registry.Entry = &.{},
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
            .shells = .{ .gpa = gpa, .io = io, .environ = environ },
            .agents = .{ .gpa = gpa, .io = io, .environ = environ, .root = root },
            .tasks = .{ .gpa = gpa, .io = io },
            .chats_arena = .init(gpa),
            .skills_arena = .init(gpa),
            .models_arena = .init(gpa),
            .attach_arena = .init(gpa),
            .programs_arena = .init(gpa),
            .speech = .init(gpa, io, environ, root, speechWake, a),
        };
        a.engine = .{ .gpa = gpa, .io = io, .router = &a.route, .ledger = &a.ledger, .pool = &a.pool, .queue = &a.queue, .shells = &a.shells, .agents = &a.agents };
        a.findAgents();
        a.shells.changed = shellsChanged;
        a.shells.changed_ctx = a;
        a.tasks.queue = &a.queue;
        a.reloadChats();
        a.reloadSkills();
        if (a.cfg.broken) a.setBanner("config.json could not be read; it was saved as config.json.broken and defaults are in use.");
        return a;
    }

    pub fn destroy(a: *App) void {
        a.speech.deinit();
        a.engine.deinit();
        a.agents.deinit();
        a.shells.deinit();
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
        a.stream.step_arena.deinit();
        a.stream.provider.deinit(a.gpa);
        a.stream.model.deinit(a.gpa);
        a.stream.notice.deinit(a.gpa);
        a.banner.deinit(a.gpa);
        if (a.conv) |*c| c.deinit();
        a.composer.deinit();
        a.speech_url_field.deinit();
        a.speech_model_field.deinit();
        a.speech_key_field.deinit();
        var drafts = a.drafts.iterator();
        while (drafts.next()) |d| {
            a.gpa.free(d.key_ptr.*);
            a.gpa.free(d.value_ptr.*);
        }
        a.drafts.deinit(a.gpa);
        a.queued.deinit(a.gpa);
        a.attached.deinit(a.gpa);
        a.attach_arena.deinit();
        a.programs_arena.deinit();
        a.search.deinit();
        var it = a.keys.keyIterator();
        while (it.next()) |k| a.gpa.free(k.*);
        a.keys.deinit(a.gpa);
        a.chat_rows.deinit(a.gpa);
        a.chats_arena.deinit();
        a.skills_arena.deinit();
        a.models_arena.deinit();
        a.root.close();
        a.gpa.destroy(a);
    }

    fn noWake(_: *anyopaque) void {}

    /// From a command's thread.
    fn shellsChanged(p: *anyopaque) void {
        const a: *App = @ptrCast(@alignCast(p));
        a.queue.push(.shells);
    }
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
        a.chat_rows.clearRetainingCapacity();
        a.chats = &.{};
        const rows = history.list(a.chats_arena.allocator(), a.root) catch return;
        a.chat_rows.appendSlice(a.gpa, rows) catch return;
        a.chats = a.chat_rows.items;
    }

    fn touchChat(a: *App, id: []const u8) void {
        for (a.chats, 0..) |*meta, i| {
            if (!std.mem.eql(u8, meta.id, id)) continue;
            meta.updated = util.nowSec(a.io);
            const changed = meta.*;
            std.mem.copyBackwards(history.Meta, a.chats[1 .. i + 1], a.chats[0..i]);
            a.chats[0] = changed;
            return;
        }
        if (a.conv) |conv| if (std.mem.eql(u8, conv.id, id)) {
            const al = a.chats_arena.allocator();
            a.chat_rows.ensureUnusedCapacity(a.gpa, 1) catch return a.failed("Could not update chat list", error.OutOfMemory);
            const own_id = al.dupe(u8, id) catch return a.failed("Could not update chat list", error.OutOfMemory);
            const title = al.dupe(u8, conv.title) catch return a.failed("Could not update chat list", error.OutOfMemory);
            const now = util.nowSec(a.io);
            a.chat_rows.insertAssumeCapacity(0, .{ .id = own_id, .title = title, .created = now, .updated = now });
            a.chats = a.chat_rows.items;
        };
    }

    /// The open chat's id, "" for one not begun.
    fn chatId(a: *const App) []const u8 {
        return if (a.conv) |c| c.id else "";
    }

    /// Sets the composer's text aside for chat `id`, replacing what was kept.
    fn keepDraft(a: *App, id: []const u8, text: []const u8) void {
        if (a.drafts.fetchRemove(id)) |old| {
            a.gpa.free(old.key);
            a.gpa.free(old.value);
        }
        if (text.len == 0) return;
        const key = a.gpa.dupe(u8, id) catch return;
        const value = a.gpa.dupe(u8, text) catch return a.gpa.free(key);
        a.drafts.put(a.gpa, key, value) catch {
            a.gpa.free(key);
            a.gpa.free(value);
        };
    }

    /// Brings chat `id`'s draft into the composer.
    fn takeDraft(a: *App, id: []const u8) void {
        a.composer.set(a.drafts.get(id) orelse "");
        a.keepDraft(id, "");
    }

    pub fn newChat(a: *App) void {
        const leaving = a.conv != null;
        if (leaving) a.keepDraft(a.chatId(), a.composer.text());
        defer if (leaving) a.takeDraft("");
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
        a.keepDraft(a.chatId(), a.composer.text());
        if (a.conv) |*c| c.deinit();
        a.conv = next;
        a.takeDraft(a.chatId());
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
            a.takeDraft("");
        };
        a.keepDraft(own, "");
        history.delete(a.root, own);
        a.agents.forget(own);
        for (a.chats, 0..) |meta, i| if (std.mem.eql(u8, meta.id, own)) {
            _ = a.chat_rows.orderedRemove(i);
            a.chats = a.chat_rows.items;
            break;
        };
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

    /// Looks for the agents' programs (a few file checks; nothing is run).
    pub fn findAgents(a: *App) void {
        _ = a.programs_arena.reset(.retain_capacity);
        for ([_]cli.Cli{ .claude, .codex, .opencode, .fx }) |kind|
            a.programs.set(kind, cli.find(a.programs_arena.allocator(), a.io, a.environ, kind) orelse "");
    }

    pub fn program(a: *const App, p: registry.Provider) []const u8 {
        return a.programs.get(p.cli);
    }

    /// Renews old model lists, looking at most every ten minutes.
    pub fn refreshModels(a: *App) void {
        if (!a.live) return;
        const now = util.nowSec(a.io);
        if (now - a.refreshed < 600) return;
        a.refreshed = now;
        a.tasks.refresh(a);
    }

    /// Whether rotation may use the provider now: added, on, and with what it
    /// needs to sign requests.
    pub fn connected(a: *App, p: registry.Provider) bool {
        const s = a.cfg.setting(p.id) orelse return false;
        if (!s.enabled) return false;
        if (p.cli != .none) return a.program(p).len > 0;
        return p.keyless or a.hasKey(p.id);
    }

    /// A provider's models: its own list if asked for, else the catalog's.
    pub fn modelsOf(a: *App, p: registry.Provider) []const registry.Entry {
        if (std.mem.eql(u8, a.models_for[0..a.models_for_len], p.id)) return a.models_list;
        _ = a.models_arena.reset(.retain_capacity);
        const al = a.models_arena.allocator();
        a.models_listed = registry.discovered(al, a.root, p.id).len > 0;
        a.models_list = registry.entries(al, a.root, p) catch &.{};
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

    /// Opens a project folder for the coding tools, or none ("").
    pub fn setFolder(a: *App, path: []const u8) void {
        var v = a.cfg.value;
        v.folder = path;
        a.cfg.commit(v) catch |e| a.failed("Could not save", e);
    }

    pub fn enableProvider(a: *App, id: []const u8, on: bool) void {
        var s = a.cfg.setting(id) orelse config.ProviderSetting{ .id = id };
        s.enabled = on;
        // A disconnected agent is not left running.
        if (!on and std.mem.startsWith(u8, id, "cli-")) a.agents.drop();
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
        if (typed.len == 0 and a.attached.items.len == 0) return;
        if (a.engine.busy()) {
            if (a.attached.items.len > 0) return a.setBanner("Files can be sent once the answer ends.");
            return a.enqueue(typed);
        }
        a.sendText(typed, a.attached.items) catch |e| return a.failed("Could not send", e);
        a.composer.clear();
        a.detach(null);
    }

    pub fn attachFile(a: *App, path: []const u8) void {
        if (a.attached.items.len == attach.max_files) return a.setBanner("A prompt takes at most 5 files.");
        const al = a.attach_arena.allocator();
        const file = attach.load(al, a.io, path) catch |e| {
            var buf: [400]u8 = undefined;
            return a.setBanner(std.fmt.bufPrint(&buf, "{s} {s}.", .{ std.fs.path.basename(path), attach.explain(e) }) catch "That file could not be attached.");
        };
        a.attached.append(a.gpa, file) catch return;
    }

    /// Removes one waiting file, or all of them (null).
    pub fn detach(a: *App, index: ?usize) void {
        if (index) |i| {
            _ = a.attached.orderedRemove(i);
        } else a.attached.clearRetainingCapacity();
        if (a.attached.items.len == 0) _ = a.attach_arena.reset(.free_all);
    }

    fn enqueue(a: *App, typed: []const u8) void {
        if (!a.liveHere()) return a.setBanner("Another chat is being answered. This stays here until it ends.");
        if (a.queued.items.len > 0) a.queued.appendSlice(a.gpa, "\n\n") catch return;
        a.queued.appendSlice(a.gpa, typed) catch return;
        a.composer.clear();
    }

    /// Takes the queued prompt back to where it can be edited.
    pub fn unqueue(a: *App) void {
        if (a.queued.items.len == 0) return;
        const here = std.mem.eql(u8, a.chatId(), a.liveId());
        const now = if (here) a.composer.text() else a.drafts.get(a.liveId()) orelse "";
        const joined = if (now.len == 0) a.gpa.dupe(u8, a.queued.items) catch return else std.mem.concat(a.gpa, u8, &.{ a.queued.items, "\n\n", now }) catch return;
        defer a.gpa.free(joined);
        if (here) a.composer.set(joined) else a.keepDraft(a.liveId(), joined);
        a.queued.clearRetainingCapacity();
    }

    /// After a turn: the queued prompt goes, if its chat is still open and
    /// the turn went well; otherwise it waits in that chat's composer.
    fn sendQueued(a: *App, ok: bool) void {
        if (a.queued.items.len == 0) return;
        if (!ok or !std.mem.eql(u8, a.chatId(), a.liveId())) return a.unqueue();
        const next = a.gpa.dupe(u8, a.queued.items) catch return;
        defer a.gpa.free(next);
        a.queued.clearRetainingCapacity();
        // The finished turn's thread is let go before the next one starts.
        a.engine.join();
        a.sendText(next, &.{}) catch |e| a.failed("Could not send", e);
    }

    fn sendText(a: *App, typed: []const u8, files_sent: []const attach.Attachment) !void {
        var arena: std.heap.ArenaAllocator = .init(a.gpa);
        defer arena.deinit();
        const al = arena.allocator();
        if (a.conv == null) {
            const id = try util.newId(a.io, al);
            a.conv = try history.Conversation.create(a.gpa, a.root, id, history.titleFrom(if (typed.len > 0) typed else files_sent[0].name));
        }
        a.refreshModels();
        const conv = &a.conv.?;
        try conv.add(a.root, .{ .role = .user, .content = typed, .files = files_sent, .time = util.nowSec(a.io) });
        a.touchChat(conv.id);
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

    /// Whether the open conversation is still waiting for its answer: the
    /// turn failed, was stopped, or Clover quit during it.
    pub fn unanswered(a: *const App) bool {
        if (a.engine.running.load(.acquire)) return false;
        const conv = if (a.conv) |*c| c else return false;
        const messages = conv.messages.items;
        return messages.len > 0 and messages[messages.len - 1].role != .assistant;
    }

    /// Asks again now, forgetting any rest the providers were given. The
    /// conversation is kept as it is, so tools already run are not repeated.
    pub fn retry(a: *App) void {
        if (!a.unanswered()) return;
        for (a.cfg.value.providers) |s| a.route.reset(s.id);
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
            try endpoints.append(al, .{ .id = p.id, .name = p.name, .base_url = p.base_url, .keyless = p.keyless, .cli = p.cli, .program = a.program(p) });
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
        // Skills loaded above go to installed agents too; what follows is
        // about Clover's own tools, which they do not have.
        var agent_text: std.ArrayList(u8) = .empty;
        try agent_text.appendSlice(al, system.items);
        // Clover's skills, which agents read as files (their own are off).
        if (offered.items.len > 0 and use_tools and a.cfg.value.folder.len > 0) {
            try agent_text.appendSlice(al, "\n\nSkills: when a task calls for one, read the SKILL.md in its directory and follow it.");
            for (offered.items) |s| try agent_text.print(al, "\n- {s}: {s} ({s})", .{ s.name, util.clip(s.description, 200), s.dir });
        }
        const agent_system = std.mem.trim(u8, agent_text.items, "\n");
        if (offered.items.len > 0 and use_tools) {
            try system.appendSlice(al, "\n\nSkills you can load with the use_skill tool when a task calls for one:");
            for (offered.items) |s| try system.print(al, "\n- {s}: {s}", .{ s.name, util.clip(s.description, 200) });
        }

        var folder = a.cfg.value.folder;
        if (!use_tools) folder = "";
        if (folder.len > 0) {
            if (std.Io.Dir.cwd().statFile(a.io, folder, .{})) |_| {} else |_| folder = "";
        }
        if (folder.len > 0) {
            try system.print(al, "\n\nYou can work in the project folder {s} with the bash, read_file, write_file and edit_file tools. Paths are relative to it.", .{folder});
            const running = try a.shells.list(al, 0);
            for (running) |s| if (s.background) try system.print(al, "\nBackground command {d} ({s}): {s}", .{ s.id, @tagName(s.state), util.clip(s.command, 200) });
        }

        a.stream.clear(a.gpa);
        a.banner.clearRetainingCapacity();
        if (use_tools and a.cfg.value.folder.len > 0 and folder.len == 0) a.setBanner("The project folder is gone, so this answer has no file or command tools.");
        a.stream.started_ms = util.nowMs(a.io);
        a.live_len = @min(conv.id.len, a.live_id.len);
        @memcpy(a.live_id[0..a.live_len], conv.id[0..a.live_len]);
        a.root.dir.createDirPath(a.io, "scratch") catch {};
        var real: [std.fs.max_path_bytes]u8 = undefined;
        const scratch = if (a.root.dir.realPathFile(a.io, "scratch", &real)) |n| try al.dupe(u8, real[0..n]) else |_| "";

        try a.engine.start(.{
            .agent_system = agent_system,
            .chat = conv.id,
            .scratch = scratch,
            .endpoints = endpoints.items,
            .candidates = candidates.items,
            .round_robin = a.cfg.value.strategy == .round_robin,
            .system = std.mem.trim(u8, system.items, "\n"),
            .messages = conv.messages.items,
            .mcp = servers.items,
            .skills = if (use_tools) offered.items else &.{},
            .effort = a.cfg.value.effort,
            .folder = folder,
            .mode = a.cfg.value.mode,
        });
    }

    pub fn stop(a: *App) void {
        // Stopping means stop: nothing queued follows by itself.
        a.unqueue();
        a.clearApproval();
        a.engine.stop();
    }

    pub fn decide(a: *App, d: engine.Decision) void {
        a.clearApproval();
        a.engine.decide(d);
    }

    fn clearApproval(a: *App) void {
        if (a.approval) |p| {
            a.gpa.free(p.title);
            a.gpa.free(p.detail);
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

    /// Takes in what voice input finished. True if anything changed.
    fn drainSpeech(a: *App) bool {
        const running = a.speech.download_thread != null;
        switch (a.speech.poll()) {
            // A finished download, or a recording ended by its time limit.
            .none => return (running and a.speech.download_thread == null) or (if (a.speech.recorder) |r| !r.recording() else false),
            .problem => |why| {
                var buf: [200]u8 = undefined;
                a.setBanner(std.fmt.bufPrint(&buf, "Voice input failed: {s}", .{why}) catch "Voice input failed.");
            },
            .text => |said| if (said.len == 0) a.setBanner("Nothing was heard. If macOS just asked for the microphone, try again.") else {
                // Added to what is there, never sent by itself.
                const typed = a.composer.text();
                const joined = if (typed.len == 0) a.gpa.dupe(u8, said) catch return true else std.mem.concat(a.gpa, u8, &.{ typed, " ", said }) catch return true;
                defer a.gpa.free(joined);
                a.composer.set(joined);
                a.composer.focus();
            },
        }
        return true;
    }

    /// Applies what the other threads reported. True if anything changed.
    pub fn drain(a: *App) bool {
        var batch = a.queue.take();
        defer a.queue.recycle(&batch);
        for (batch.items) |*o| {
            defer o.arena.deinit();
            switch (o.event) {
                .started => |s| {
                    replace(a.gpa, &a.stream.provider, s.provider);
                    replace(a.gpa, &a.stream.model, s.model);
                    a.stream.content.clearRetainingCapacity();
                    a.stream.reasoning.clearRetainingCapacity();
                    a.stream.clearSteps(a.gpa);
                },
                .content => |t| a.stream.content.appendSlice(a.gpa, t) catch {
                    a.engine.stop();
                    a.failed("Could not display the answer", error.OutOfMemory);
                },
                .reasoning => |t| a.stream.reasoning.appendSlice(a.gpa, t) catch {
                    a.engine.stop();
                    a.failed("Could not display reasoning", error.OutOfMemory);
                },
                .notice => |t| replace(a.gpa, &a.stream.notice, t),
                .step => |st| a.stream.step(a.gpa, st) catch {},
                .approval => |p| {
                    a.clearApproval();
                    const title = a.gpa.dupe(u8, p.title) catch continue;
                    const detail = a.gpa.dupe(u8, p.detail) catch continue;
                    a.approval = .{ .title = title, .detail = detail };
                },
                .shells => a.shells.dirty.store(false, .release),
                .message => |m| {
                    a.keep(m) catch |e| a.failed("Could not save the answer", e);
                    if (m.role == .assistant) {
                        a.stream.content.clearRetainingCapacity();
                        a.stream.reasoning.clearRetainingCapacity();
                        a.stream.clearSteps(a.gpa);
                    }
                },
                .done => |d| {
                    if (d.err.len > 0) a.setBanner(d.err);
                    a.stream.clear(a.gpa);
                    a.clearApproval();
                    a.touchChat(a.liveId());
                    a.sendQueued(d.err.len == 0);
                },
                .task => |t| {
                    a.forgetModels();
                    a.tasks.apply(a, t);
                },
            }
        }
        const queue_failed = a.queue.failed.swap(false, .acq_rel);
        if (queue_failed) {
            a.engine.stop();
            a.setBanner("The event queue ran out of memory or exceeded its limit. The turn was stopped.");
        }
        const spoke = a.drainSpeech();
        return batch.items.len > 0 or spoke or queue_failed;
    }
};
