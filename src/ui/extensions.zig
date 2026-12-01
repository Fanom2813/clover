//! MCP servers, skills and agents.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const widgets = @import("widgets.zig");
const config = @import("../core/config.zig");
const secrets = @import("../core/secrets.zig");
const util = @import("../core/util.zig");
const net = @import("../core/net.zig");
const tools = @import("../chat/tools.zig");
const commandline = @import("../mcp/commandline.zig");
const App = @import("../app.zig").App;
const Forms = @import("forms.zig").Forms;

fn commit(app: *App, v: config.Config) void {
    app.cfg.commit(v) catch |e| app.failed("Could not save", e);
}

pub fn mcp(c: *ui.Context, app: *App, f: *Forms) void {
    const th = c.theme;
    const page = widgets.Page.begin(c, "mcp");
    defer page.end();
    widgets.heading(c, "MCP servers", "Their tools are offered to the model. Clover asks you before running any of them.");

    var remove: ?usize = null;
    var toggle: ?usize = null;
    for (app.cfg.value.mcp, 0..) |s, i| {
        ui.keyInt(c, i);
        const card = widgets.card(c);
        defer card.end();
        {
            const head = ui.div(c).row().wFull().gap(8).itemsCenter();
            defer head.end();
            ui.text(c, s.name, .{ .size = 14, .weight = .semibold });
            widgets.tag(c, if (s.kind == .stdio) "stdio" else "HTTP", th.muted);
            ui.spacer(c);
            var on = s.enabled;
            if (ui.toggle(c, "", &on)) toggle = i;
            if (widgets.button(c, "Test", .secondary)) app.tasks.probe(app, s);
            if (widgets.iconButton(c, "trash", "Remove server", false)) remove = i;
        }
        ui.text(c, if (s.kind == .stdio) std.mem.join(c.alloc(), " ", s.command) catch "" else s.url, .{ .size = 12, .family = theme.mono, .color = th.muted, .wrap = true });
        const status = app.tasks.status.getPtr(.probe);
        if (status.about(s.name)) |t| ui.text(c, t, .{ .size = 12, .color = if (status.ok) th.success else th.danger, .wrap = true });
    }

    widgets.section(c, "ADD A SERVER");
    {
        ui.key(c, "add-mcp");
        const card = widgets.card(c);
        defer card.end();
        _ = ui.segmented(c, &.{ "Command (stdio)", "URL (HTTP)" }, &f.mcp_kind);
        _ = widgets.field(c, &f.mcp_name, "Name (letters, digits, - and _)", false);
        if (f.mcp_kind == 0) {
            _ = widgets.field(c, &f.mcp_command, "Command, e.g. npx -y @modelcontextprotocol/server-filesystem /path", false);
            ui.text(c, "Environment, one NAME=value per line. Values go to the credential store.", .{ .size = 12, .color = th.muted });
            _ = ui.textArea(c, &f.mcp_env, .{ .placeholder = "API_TOKEN=…", .size = 12, .min_lines = 2, .max_lines = 6, .bare = false, .submit_on_return = false });
        } else {
            _ = widgets.field(c, &f.mcp_command, "https://example.com/mcp", false);
            _ = widgets.field(c, &f.mcp_token, "Bearer token (optional, kept in the credential store)", true);
        }
        const row = ui.div(c).row().wFull().justifyEnd();
        defer row.end();
        if (widgets.button(c, "Add server", .primary)) addServer(app, f);
    }

    if (toggle) |i| {
        const list = c.alloc().dupe(config.McpServer, app.cfg.value.mcp) catch return;
        list[i].enabled = !list[i].enabled;
        var v = app.cfg.value;
        v.mcp = list;
        commit(app, v);
        _ = app.closeServers();
    }
    if (remove) |i| removeServer(app, i);
}

fn removeServer(app: *App, i: usize) void {
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const s = app.cfg.value.mcp[i];
    if (!app.closeServers()) return app.setBanner("Wait for the answer or test to finish before removing a server.");
    for (s.env) |name| secrets.delete(a, tools.Pool.account(a, s.name, name) catch return) catch {};
    secrets.delete(a, tools.Pool.account(a, s.name, "token") catch return) catch {};
    var list: std.ArrayList(config.McpServer) = .empty;
    list.appendSlice(a, app.cfg.value.mcp) catch return;
    _ = list.orderedRemove(i);
    var v = app.cfg.value;
    v.mcp = list.items;
    commit(app, v);
}

pub fn addServer(app: *App, f: *Forms) void {
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const name = std.mem.trim(u8, f.mcp_name.text(), " ");
    if (!util.isSafeName(name)) return app.setBanner("A server name uses letters, digits, - and _.");
    for (app.cfg.value.mcp) |s| if (std.mem.eql(u8, s.name, name)) return app.setBanner("A server with that name exists.");
    var server: config.McpServer = .{ .name = name, .kind = if (f.mcp_kind == 0) .stdio else .http };
    if (server.kind == .stdio) {
        server.command = commandline.split(a, f.mcp_command.text()) catch return app.setBanner("The command has an unclosed quote.");
        if (server.command.len == 0) return app.setBanner("Enter the command that starts the server.");
        var names: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, f.mcp_env.text(), '\n');
        while (lines.next()) |line| {
            const l = std.mem.trim(u8, line, " \r");
            if (l.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, l, '=') orelse return app.setBanner("Each environment line is NAME=value.");
            const key = l[0..eq];
            if (!util.isSafeName(key)) return app.setBanner("An environment name uses letters, digits and _.");
            const account = tools.Pool.account(a, name, key) catch return;
            secrets.set(a, account, l[eq + 1 ..]) catch |e| return app.setBanner(secrets.explain(e));
            names.append(a, key) catch return;
        }
        server.env = names.items;
    } else {
        server.url = std.mem.trim(u8, f.mcp_command.text(), " ");
        net.checkUrl(server.url) catch return app.setBanner("The URL must be https, or http to this computer.");
        if (f.mcp_token.text().len > 0) {
            const account = tools.Pool.account(a, name, "token") catch return;
            secrets.set(a, account, f.mcp_token.text()) catch |e| return app.setBanner(secrets.explain(e));
        }
    }
    var list: std.ArrayList(config.McpServer) = .empty;
    list.appendSlice(a, app.cfg.value.mcp) catch return;
    list.append(a, server) catch return;
    var v = app.cfg.value;
    v.mcp = list.items;
    commit(app, v);
    inline for (.{ &f.mcp_env, &f.mcp_token }) |b| {
        std.crypto.secureZero(u8, b.buf.items);
        b.clear();
    }
    f.mcp_name.clear();
    f.mcp_command.clear();
}

pub fn skills(c: *ui.Context, app: *App, f: *Forms) void {
    const th = c.theme;
    const page = widgets.Page.begin(c, "skills");
    defer page.end();
    widgets.heading(c, "Skills", "Folders with a SKILL.md. The model loads one when a task calls for it, or start a message with /name. Scripts run only after you allow them.");
    {
        const row = ui.div(c).row().wFull().gap(8);
        defer row.end();
        if (widgets.iconTextButton(c, "folder", "Open skills folder", .secondary)) {
            const path = std.fs.path.join(c.alloc(), &.{ app.root.path, "skills" }) catch return;
            _ = nanoui.shell.openPath(path);
        }
        if (widgets.iconTextButton(c, "arrow.clockwise", "Rescan", .secondary)) app.reloadSkills();
    }
    var claude = app.cfg.value.claude_skills;
    if (widgets.toggleRow(c, "Also use Claude Code's skills", "Read ~/.claude/skills", &claude)) {
        var v = app.cfg.value;
        v.claude_skills = claude;
        commit(app, v);
        app.reloadSkills();
    }
    widgets.section(c, "NEW SKILL");
    {
        ui.key(c, "new-skill");
        const row = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer row.end();
        const entry = widgets.field(c, &f.skill_name, "name-of-the-skill", false);
        if (widgets.button(c, "Create", .primary) or entry.submitted) createSkill(app, f);
    }
    widgets.section(c, c.print("{d} FOUND", .{app.skills.len}));
    for (app.skills, 0..) |s, i| {
        ui.keyInt(c, i);
        const card = widgets.card(c);
        defer card.end();
        var on = app.skillEnabled(s.name);
        {
            const head = ui.div(c).row().wFull().gap(8).itemsCenter();
            defer head.end();
            ui.text(c, s.name, .{ .size = 13.5, .family = theme.mono, .weight = .medium });
            ui.spacer(c);
            if (widgets.iconButton(c, "folder", "Open folder", false)) _ = nanoui.shell.openPath(s.dir);
            if (ui.toggle(c, "", &on)) setSkill(app, s.name, on);
        }
        if (s.description.len > 0) ui.text(c, s.description, .{ .size = 12.5, .color = th.muted, .wrap = true, .max_lines = 3 });
    }
}

fn createSkill(app: *App, f: *Forms) void {
    const name = std.mem.trim(u8, f.skill_name.text(), " ");
    if (!util.isSafeName(name)) return app.setBanner("A skill name uses letters, digits, - and _.");
    var buf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "skills/{s}/SKILL.md", .{name}) catch return;
    if (app.root.dir.access(app.io, path, .{})) |_| return app.setBanner("That skill exists.") else |_| {}
    var body: [400]u8 = undefined;
    const text = std.fmt.bufPrint(&body, "---\nname: {s}\ndescription: Say when this skill should be used.\n---\n\n# {s}\n\nWrite the instructions here.\n", .{ name, name }) catch return;
    app.root.write(path, text) catch |e| return app.failed("Could not create the skill", e);
    f.skill_name.clear();
    app.reloadSkills();
}

fn setSkill(app: *App, name: []const u8, on: bool) void {
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList([]const u8) = .empty;
    for (app.cfg.value.disabled_skills) |d| if (!std.mem.eql(u8, d, name)) list.append(a, d) catch return;
    if (!on) list.append(a, name) catch return;
    var v = app.cfg.value;
    v.disabled_skills = list.items;
    commit(app, v);
}

pub fn agents(c: *ui.Context, app: *App, f: *Forms) void {
    const th = c.theme;
    const page = widgets.Page.begin(c, "agents");
    defer page.end();
    widgets.heading(c, "Agents", "A system prompt with its own model, tools and skills. Pick one beside the composer.");
    var edit: ?config.Agent = null;
    var remove: ?usize = null;
    for (app.cfg.value.agents, 0..) |g, i| {
        ui.keyInt(c, i);
        const card = widgets.card(c);
        defer card.end();
        {
            const head = ui.div(c).row().wFull().gap(8).itemsCenter();
            defer head.end();
            ui.text(c, g.name, .{ .size = 14, .weight = .semibold });
            if (g.provider.len > 0) widgets.tag(c, g.provider, th.accent);
            ui.spacer(c);
            if (widgets.iconButton(c, "pencil", "Edit agent", false)) edit = g;
            if (widgets.iconButton(c, "trash", "Delete agent", false)) remove = i;
        }
        if (g.prompt.len > 0) ui.text(c, util.clip(g.prompt, 300), .{ .size = 12.5, .color = th.muted, .wrap = true, .max_lines = 3 });
    }
    if (!f.agent_open) {
        const row = ui.div(c).row().wFull();
        defer row.end();
        if (widgets.iconTextButton(c, "plus", "New agent", .primary)) editAgent(app, f, .{ .name = "" });
    } else form(c, app, f);
    if (edit) |g| editAgent(app, f, g);
    if (remove) |i| removeAgent(app, i);
}

fn editAgent(app: *App, f: *Forms, g: config.Agent) void {
    f.agent_open = true;
    f.agent_editing_len = @min(g.name.len, f.agent_editing.len);
    @memcpy(f.agent_editing[0..f.agent_editing_len], g.name[0..f.agent_editing_len]);
    f.agent_name.set(g.name);
    f.agent_prompt.set(g.prompt);
    f.agent_provider.set(g.provider);
    f.agent_model.set(g.model);
    f.agent_tools = g.use_tools;
    f.agent_skills.clearRetainingCapacity();
    for (g.skills) |s| f.agent_skills.print(app.gpa, "{s}\n", .{s}) catch {};
}

fn hasLine(list: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, '\n');
    while (it.next()) |l| if (std.mem.eql(u8, l, name)) return true;
    return false;
}

fn form(c: *ui.Context, app: *App, f: *Forms) void {
    const th = c.theme;
    widgets.section(c, if (f.agent_editing_len == 0) "NEW AGENT" else "EDIT AGENT");
    ui.key(c, "agent-form");
    const card = widgets.card(c);
    defer card.end();
    _ = widgets.field(c, &f.agent_name, "Name", false);
    _ = ui.textArea(c, &f.agent_prompt, .{ .placeholder = "Instructions the agent always follows", .size = 13, .min_lines = 4, .max_lines = 14, .bare = false, .submit_on_return = false });
    _ = widgets.field(c, &f.agent_provider, "Provider id to pin (empty rotates), e.g. groq", false);
    _ = widgets.field(c, &f.agent_model, "Model id to pin with it", false);
    _ = widgets.toggleRow(c, "May use tools", "MCP servers and skills", &f.agent_tools);
    if (app.skills.len > 0) {
        ui.text(c, "Always loaded skills", .{ .size = 12, .color = th.muted });
        for (app.skills, 0..) |s, i| {
            ui.keyInt(c, i);
            var on = hasLine(f.agent_skills.items, s.name);
            if (ui.checkbox(c, s.name, &on)) {
                if (on) f.agent_skills.print(app.gpa, "{s}\n", .{s.name}) catch {} else {
                    const needle = c.print("{s}\n", .{s.name});
                    if (std.mem.indexOf(u8, f.agent_skills.items, needle)) |at| f.agent_skills.replaceRange(app.gpa, at, needle.len, "") catch {};
                }
            }
        }
    }
    const row = ui.div(c).row().wFull().gap(8).justifyEnd();
    defer row.end();
    if (widgets.button(c, "Cancel", .ghost)) f.agent_open = false;
    if (widgets.button(c, "Save agent", .primary)) saveAgent(app, f);
}

pub fn saveAgent(app: *App, f: *Forms) void {
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const name = std.mem.trim(u8, f.agent_name.text(), " ");
    if (name.len == 0 or name.len > 60) return app.setBanner("Give the agent a short name.");
    const old = f.agent_editing[0..f.agent_editing_len];
    var picked: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, f.agent_skills.items, '\n');
    while (it.next()) |s| picked.append(a, s) catch return;
    const next: config.Agent = .{
        .name = name,
        .prompt = f.agent_prompt.text(),
        .provider = std.mem.trim(u8, f.agent_provider.text(), " "),
        .model = std.mem.trim(u8, f.agent_model.text(), " "),
        .use_tools = f.agent_tools,
        .skills = picked.items,
    };
    var list: std.ArrayList(config.Agent) = .empty;
    var replaced = false;
    for (app.cfg.value.agents) |g| {
        if (old.len > 0 and std.mem.eql(u8, g.name, old)) {
            list.append(a, next) catch return;
            replaced = true;
        } else if (std.mem.eql(u8, g.name, name)) {
            return app.setBanner("An agent with that name exists.");
        } else list.append(a, g) catch return;
    }
    if (!replaced) list.append(a, next) catch return;
    var v = app.cfg.value;
    v.agents = list.items;
    if (old.len > 0 and std.mem.eql(u8, v.agent, old)) v.agent = name;
    commit(app, v);
    f.agent_open = false;
}

fn removeAgent(app: *App, i: usize) void {
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    var list: std.ArrayList(config.Agent) = .empty;
    list.appendSlice(arena.allocator(), app.cfg.value.agents) catch return;
    const gone = list.orderedRemove(i);
    var v = app.cfg.value;
    v.agents = list.items;
    if (std.mem.eql(u8, v.agent, gone.name)) v.agent = "";
    commit(app, v);
}
