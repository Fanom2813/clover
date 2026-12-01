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
    widgets.intro(c, "Their tools are offered to the model. Clover asks you before running any of them.");
    if (widgets.sectionWith(c, "Servers", "plus", "Add server")) openServerForm(f);
    var remove: ?usize = null;
    var toggle: ?usize = null;
    {
        const g = widgets.group(c);
        defer g.end();
        const servers = app.cfg.value.mcp;
        if (servers.len == 0) widgets.empty(c, "wrench.and.screwdriver", "No servers yet", "Add one to give the model its tools.");
        const status = app.tasks.status.getPtr(.probe);
        for (servers, 0..) |s, i| {
            ui.keyInt(c, i);
            const where = if (s.kind == .stdio) std.mem.join(c.alloc(), " ", s.command) catch "" else s.url;
            const said = status.about(s.name);
            const r = widgets.row(c, s.name, .{
                .detail = where,
                .mono = true,
                .first = i == 0,
                .lines = 2,
                .status = said orelse (if (s.kind == .stdio) "Command" else "HTTP"),
                .status_color = if (said != null) (if (status.ok) th.success else th.danger) else null,
            });
            defer r.end();
            if (widgets.button(c, "Test", .ghost)) app.tasks.probe(app, s);
            if (widgets.iconButton(c, "trash", "Remove server", false)) remove = i;
            var on = s.enabled;
            if (ui.toggle(c, "", &on)) toggle = i;
        }
        if (widgets.addRow(c, "Add server", false)) openServerForm(f);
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

fn openServerForm(f: *Forms) void {
    f.mcp_open = true;
    f.mcp_name.focus();
}

/// The forms that open over the page: drawn by the root view, last.
pub fn dialogs(c: *ui.Context, app: *App, f: *Forms) void {
    serverDialog(c, app, f);
    skillDialog(c, app, f);
    agentDialog(c, app, f);
}

fn serverDialog(c: *ui.Context, app: *App, f: *Forms) void {
    const th = c.theme;
    const d = widgets.dialog(c, "mcp-dialog", &f.mcp_open, "Add an MCP server", "A program Clover starts, or an address it calls. Secrets go to the credential store.", 520) orelse return;
    _ = ui.segmented(c, &.{ "Command (stdio)", "URL (HTTP)" }, &f.mcp_kind);
    _ = widgets.labeled(c, "Name", &f.mcp_name, "letters, digits, - and _", false);
    if (f.mcp_kind == 0) {
        _ = widgets.labeled(c, "Command", &f.mcp_command, "npx -y @modelcontextprotocol/server-filesystem /path", false);
        const col = ui.div(c).column().wFull().gap(6);
        defer col.end();
        ui.text(c, "Environment", .{ .size = 12, .weight = .medium, .color = th.muted });
        _ = ui.textArea(c, &f.mcp_env, .{ .placeholder = "API_TOKEN=… (one NAME=value per line)", .size = 12.5, .min_lines = 2, .max_lines = 6, .bare = false, .submit_on_return = false });
    } else {
        _ = widgets.labeled(c, "Address", &f.mcp_command, "https://example.com/mcp", false);
        _ = widgets.labeled(c, "Bearer token", &f.mcp_token, "Optional", true);
    }
    widgets.formError(c, app);
    switch (widgets.actions(c, "Add server")) {
        .ok => if (addServer(app, f)) {
            f.mcp_open = false;
        },
        .cancel => f.mcp_open = false,
        .none => {},
    }
    _ = d.end();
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

/// True when the server was added.
pub fn addServer(app: *App, f: *Forms) bool {
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const name = std.mem.trim(u8, f.mcp_name.text(), " ");
    if (!util.isSafeName(name)) return fail(app, "A server name uses letters, digits, - and _.");
    for (app.cfg.value.mcp) |s| if (std.mem.eql(u8, s.name, name)) return fail(app, "A server with that name exists.");
    var server: config.McpServer = .{ .name = name, .kind = if (f.mcp_kind == 0) .stdio else .http };
    if (server.kind == .stdio) {
        server.command = commandline.split(a, f.mcp_command.text()) catch return fail(app, "The command has an unclosed quote.");
        if (server.command.len == 0) return fail(app, "Enter the command that starts the server.");
        var names: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, f.mcp_env.text(), '\n');
        while (lines.next()) |line| {
            const l = std.mem.trim(u8, line, " \r");
            if (l.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, l, '=') orelse return fail(app, "Each environment line is NAME=value.");
            const key = l[0..eq];
            if (!util.isSafeName(key)) return fail(app, "An environment name uses letters, digits and _.");
            const account = tools.Pool.account(a, name, key) catch return false;
            secrets.set(a, account, l[eq + 1 ..]) catch |e| return fail(app, secrets.explain(e));
            names.append(a, key) catch return false;
        }
        server.env = names.items;
    } else {
        server.url = std.mem.trim(u8, f.mcp_command.text(), " ");
        net.checkUrl(server.url) catch return fail(app, "The URL must be https, or http to this computer.");
        if (f.mcp_token.text().len > 0) {
            const account = tools.Pool.account(a, name, "token") catch return false;
            secrets.set(a, account, f.mcp_token.text()) catch |e| return fail(app, secrets.explain(e));
        }
    }
    var list: std.ArrayList(config.McpServer) = .empty;
    list.appendSlice(a, app.cfg.value.mcp) catch return false;
    list.append(a, server) catch return false;
    var v = app.cfg.value;
    v.mcp = list.items;
    commit(app, v);
    inline for (.{ &f.mcp_env, &f.mcp_token }) |b| {
        std.crypto.secureZero(u8, b.buf.items);
        b.clear();
    }
    f.mcp_name.clear();
    f.mcp_command.clear();
    return true;
}

fn fail(app: *App, why: []const u8) bool {
    app.setBanner(why);
    return false;
}

pub fn skills(c: *ui.Context, app: *App, f: *Forms) void {
    const page = widgets.Page.begin(c, "skills");
    defer page.end();
    widgets.intro(c, "Folders with a SKILL.md. The model loads one when a task calls for it, or start a message with /name. Scripts run only after you allow them.");
    widgets.section(c, "Sources");
    {
        const g = widgets.group(c);
        defer g.end();
        {
            const folder = std.fs.path.join(c.alloc(), &.{ app.root.path, "skills" }) catch "";
            const r = widgets.row(c, "Clover's skills folder", .{ .detail = folder, .mono = true, .first = true });
            defer r.end();
            if (widgets.iconButton(c, "arrow.clockwise", "Look again", false)) app.reloadSkills();
            if (widgets.iconTextButton(c, "folder", "Open", .secondary)) _ = nanoui.shell.openPath(folder);
        }
        const r = widgets.settingRow(c, "Also use Claude Code's skills", "Read the ones in ~/.claude/skills too.", false);
        defer r.end();
        var claude = app.cfg.value.claude_skills;
        if (ui.toggle(c, "", &claude)) {
            var v = app.cfg.value;
            v.claude_skills = claude;
            commit(app, v);
            app.reloadSkills();
        }
    }
    if (widgets.sectionWith(c, c.print("Skills · {d}", .{app.skills.len}), "plus", "New skill")) openSkillForm(f);
    const g = widgets.group(c);
    defer g.end();
    if (app.skills.len == 0) widgets.empty(c, "sparkles", "No skills yet", "Create one, or put a folder with a SKILL.md in the skills folder.");
    for (app.skills, 0..) |s, i| {
        ui.keyInt(c, i);
        const r = widgets.row(c, s.name, .{ .detail = s.description, .first = i == 0, .lines = 2 });
        defer r.end();
        if (widgets.iconButton(c, "folder", "Open its folder", false)) _ = nanoui.shell.openPath(s.dir);
        var on = app.skillEnabled(s.name);
        if (ui.toggle(c, "", &on)) setSkill(app, s.name, on);
    }
    if (widgets.addRow(c, "New skill", false)) openSkillForm(f);
}

fn openSkillForm(f: *Forms) void {
    f.skill_open = true;
    f.skill_name.focus();
}

fn skillDialog(c: *ui.Context, app: *App, f: *Forms) void {
    const d = widgets.dialog(c, "skill-dialog", &f.skill_open, "New skill", "Clover makes its folder and a SKILL.md to fill in.", 420) orelse return;
    const entry = widgets.labeled(c, "Name", &f.skill_name, "name-of-the-skill", false);
    widgets.formError(c, app);
    const choice = widgets.actions(c, "Create");
    if (choice == .ok or entry.submitted) {
        if (createSkill(app, f)) f.skill_open = false;
    } else if (choice == .cancel) f.skill_open = false;
    _ = d.end();
}

fn createSkill(app: *App, f: *Forms) bool {
    const name = std.mem.trim(u8, f.skill_name.text(), " ");
    if (!util.isSafeName(name)) return fail(app, "A skill name uses letters, digits, - and _.");
    var buf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "skills/{s}/SKILL.md", .{name}) catch return false;
    if (app.root.dir.access(app.io, path, .{})) |_| return fail(app, "That skill exists.") else |_| {}
    var body: [400]u8 = undefined;
    const text = std.fmt.bufPrint(&body, "---\nname: {s}\ndescription: Say when this skill should be used.\n---\n\n# {s}\n\nWrite the instructions here.\n", .{ name, name }) catch return false;
    app.root.write(path, text) catch |e| {
        app.failed("Could not create the skill", e);
        return false;
    };
    f.skill_name.clear();
    app.reloadSkills();
    return true;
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
    const page = widgets.Page.begin(c, "agents");
    defer page.end();
    widgets.intro(c, "A system prompt with its own model, tools and skills. Pick one beside the composer.");
    var edit: ?config.Agent = null;
    var remove: ?usize = null;
    if (widgets.sectionWith(c, "Agents", "plus", "New agent")) edit = .{ .name = "" };
    {
        const g = widgets.group(c);
        defer g.end();
        const list = app.cfg.value.agents;
        if (list.len == 0) widgets.empty(c, "person.fill", "No agents yet", "An agent keeps instructions, a model and tools together.");
        for (list, 0..) |a, i| {
            ui.keyInt(c, i);
            const pinned = if (a.provider.len > 0) c.print("{s}{s}{s}", .{ a.provider, if (a.model.len > 0) " · " else "", a.model }) else "Rotates between providers";
            const r = widgets.row(c, a.name, .{ .detail = if (a.prompt.len > 0) util.clip(a.prompt, 300) else "No instructions", .first = i == 0, .lines = 2, .status = pinned });
            defer r.end();
            if (widgets.iconButton(c, "trash", "Delete agent", false)) remove = i;
            if (widgets.button(c, "Edit", .secondary)) edit = a;
        }
        if (widgets.addRow(c, "New agent", false)) edit = .{ .name = "" };
    }
    if (edit) |a| editAgent(app, f, a);
    if (remove) |i| removeAgent(app, i);
}

fn agentDialog(c: *ui.Context, app: *App, f: *Forms) void {
    const th = c.theme;
    const creating = f.agent_editing_len == 0;
    const d = widgets.dialog(c, "agent-dialog", &f.agent_open, if (creating) "New agent" else "Edit agent", "", 560) orelse return;
    {
        // A long form scrolls inside the dialog, its bar at the edge.
        const body = ui.div(c).column().wFull().maxH(@max(200, c.size.h - 260)).scrollY().gap(12);
        defer body.end();
        _ = widgets.labeled(c, "Name", &f.agent_name, "Reviewer", false);
        {
            const col = ui.div(c).column().wFull().gap(6);
            defer col.end();
            ui.text(c, "Instructions", .{ .size = 12, .weight = .medium, .color = th.muted });
            _ = ui.textArea(c, &f.agent_prompt, .{ .placeholder = "What the agent always does", .size = 13, .min_lines = 4, .max_lines = 12, .bare = false, .submit_on_return = false });
        }
        {
            const pair = ui.div(c).row().wFull().gap(10);
            defer pair.end();
            _ = widgets.labeled(c, "Provider", &f.agent_provider, "empty: rotate", false);
            _ = widgets.labeled(c, "Model", &f.agent_model, "pinned with it", false);
        }
        _ = widgets.toggleRow(c, "May use tools", "MCP servers and skills", &f.agent_tools);
        if (app.skills.len > 0) {
            ui.text(c, "Skills it always loads", .{ .size = 12, .weight = .medium, .color = th.muted });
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
    }
    widgets.formError(c, app);
    switch (widgets.actions(c, if (creating) "Create agent" else "Save")) {
        .ok => saveAgent(app, f),
        .cancel => f.agent_open = false,
        .none => {},
    }
    _ = d.end();
}

fn editAgent(app: *App, f: *Forms, g: config.Agent) void {
    f.agent_open = true;
    f.agent_name.focus();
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
