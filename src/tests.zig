//! Core tests: everything below the UI.
test {
    _ = @import("core/util.zig");
    _ = @import("core/sse.zig");
    _ = @import("core/net.zig");
    _ = @import("core/config.zig");
    _ = @import("core/history.zig");
    _ = @import("core/attach.zig");
    _ = @import("speech/catalog.zig");
    _ = @import("speech/worker.zig");
    _ = @import("speech/online.zig");
    _ = @import("speech/system.zig");
    _ = @import("speech/download_tests.zig");
    _ = @import("core/usage.zig");
    _ = @import("core/router.zig");
    _ = @import("core/registry.zig");
    _ = @import("core/oauth.zig");
    _ = @import("catalog/catalog.zig");
    _ = @import("providers/openai.zig");
    _ = @import("providers/limits.zig");
    _ = @import("mcp/client.zig");
    _ = @import("skills/skills.zig");
    _ = @import("mcp/commandline.zig");
    _ = @import("chat/events.zig");
    _ = @import("chat/tools.zig");
    _ = @import("chat/engine.zig");
    _ = @import("agent/shells.zig");
    _ = @import("agent/edits.zig");
    _ = @import("agent/coding.zig");
    _ = @import("cli/transcript.zig");
    _ = @import("integration_tests.zig");
    _ = @import("cli/keeper.zig");
    _ = @import("cli_tests.zig");
}
