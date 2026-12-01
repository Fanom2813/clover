//! What the screens' fields hold while they are edited.
const std = @import("std");
const ui = @import("nanoui").ui;

pub const Filter = enum { all, connected, free, no_key, local };

pub const Forms = struct {
    // Providers.
    provider_search: ui.TextBuffer = .{},
    model_search: ui.TextBuffer = .{},
    filter: usize = 0,
    selected: [64]u8 = undefined,
    selected_len: usize = 0,
    key: ui.TextBuffer = .{},
    custom_name: ui.TextBuffer = .{},
    custom_url: ui.TextBuffer = .{},
    custom_keyless: bool = false,
    // MCP.
    mcp_name: ui.TextBuffer = .{},
    mcp_command: ui.TextBuffer = .{},
    mcp_env: ui.TextBuffer = .{},
    mcp_token: ui.TextBuffer = .{},
    mcp_kind: usize = 0,
    mcp_open: bool = false,
    // Agents.
    agent_editing: [64]u8 = undefined,
    agent_editing_len: usize = 0,
    agent_open: bool = false,
    agent_name: ui.TextBuffer = .{},
    agent_prompt: ui.TextBuffer = .{},
    agent_provider: ui.TextBuffer = .{},
    agent_model: ui.TextBuffer = .{},
    agent_tools: bool = true,
    /// Skill names the edited agent always loads, newline separated.
    agent_skills: std.ArrayList(u8) = .empty,
    // Skills.
    skill_name: ui.TextBuffer = .{},
    skill_open: bool = false,
    // Providers: adding an endpoint of one's own.
    custom_open: bool = false,

    pub fn select(f: *Forms, id: []const u8) void {
        f.selected_len = @min(id.len, f.selected.len);
        @memcpy(f.selected[0..f.selected_len], id[0..f.selected_len]);
        f.wipeKey();
        f.model_search.clear();
    }

    pub fn selection(f: *const Forms) []const u8 {
        return f.selected[0..f.selected_len];
    }

    /// A typed key does not linger in memory once saved or left.
    pub fn wipeKey(f: *Forms) void {
        std.crypto.secureZero(u8, f.key.buf.items);
        f.key.clear();
    }

    pub fn deinit(f: *Forms, gpa: std.mem.Allocator) void {
        f.wipeKey();
        inline for (.{ &f.provider_search, &f.model_search, &f.key, &f.custom_name, &f.custom_url, &f.mcp_name, &f.mcp_command, &f.mcp_env, &f.mcp_token, &f.agent_name, &f.agent_prompt, &f.agent_provider, &f.agent_model, &f.skill_name }) |b| b.deinit();
        f.agent_skills.deinit(gpa);
    }
};
