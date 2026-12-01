# Limitations and open work

## Not verified

- **Linux, Windows, Apple Silicon**: the code cross-compiles, but no build has
  been run there. Their credential stores (Secret Service, Credential Manager),
  WinHTTP transport, tray and windows are untested. `.github/workflows/ci.yml`
  would run the tests on Linux and Windows; it has not run.
- **Tray**: a real click opened the compact chat (user's screenshot,
  2026-12-01), which showed macOS window buttons over its title. It is now a
  frameless popover that closes when it loses focus; that change has not been
  confirmed on screen.
- **Real provider accounts**: no key was available. Chat, failover, tools, quota
  headers and errors are tested against a local mock; one live request used
  OVHcloud's keyless endpoint. OpenRouter's browser sign-in is tested up to the
  callback; the key exchange has not run against the real service.
- **MCP**: tested with the bundled fake server and a mock HTTP server, not with
  third-party servers.
- **Accessibility**: custom buttons are labelled; VoiceOver was not tried.

## Installed agents

Checked on this Mac on 2026-12-01 with Claude Code 2.1.333, Codex 0.172.0 and
opencode 2.4.2: a refused command did nothing, an allowed one ran, a chat with
no folder answered, and no new process stayed. Not clicked through in the real
window. Their protocols change between versions; the tests use a fake agent.

- They are heavy while answering: `opencode acp` starts a private server of
  about 465 MB besides itself (130 MB). It ends with the answer. Claude Code's
  and Codex's memory was not measured.
- A cold start adds seconds. Measured once each, short prompts: first / warm /
  resumed: Claude Code 1.8 / 0.8 / 1.7 s, Codex 7.7 / 2.0 / 8.2 s, opencode
  18.9 / 3.1 / 9.5 s.
- The agent stays in memory for up to 2 idle minutes after an answer.
- Claude Code restarts when you send in a different chat.
- Agents save these sessions, so Clover's chats appear in their own histories,
  and deleting a chat in Clover does not delete the agent's copy.
- Your own MCP servers, skills, plugins and hooks are not loaded. For opencode
  this also hides models and sign-ins that come from your plugins or your
  `opencode.json` (87 models became 57 here).
- Codex can still list your skill files; they are left out of its instructions,
  which was not checked by asking a model.
- Memory while warm, one run: Claude Code about 250 MB, Codex 140 MB, opencode
  615 MB (its own two processes), each including one small test MCP server.
- Claude Code gets Read, Edit, Write, Glob, Grep, Bash and web tools only.
- Codex and Claude Code let some read-only commands through without asking.
- Their tool use shows as a notice while running; it is not kept in the chat.
- Skills reach them only with a project open (they read the files).

## Model lists

- Before Discover has run, a provider shows only the few built-in names.
- Free models without a built-in ranking are tried by context size, which says
  nothing of quality. Pin a model if that matters.
- Context size shows only where the provider lists it.
- A provider whose list is unreachable keeps its last one.

## fx

- **Not tried with a model that answered** (its provider here was down).
  Verified against the real program: the handshake, a new session, its modes
  and model list. Replies, approvals, resume, MCP and memory are not.
- It is given an empty `HOME` so your skills are not loaded, so commands it
  runs do not see your dotfiles (`git` settings, for one). Whether that keeps
  a Keychain sign-in working is untested.
- MCP servers set up in fx itself are not switched off (none were set up here).

## Free-tier figures

- Parsed from public lists; not verified with accounts.
- "Used" counts only what Clover sent from this computer. A day is the UTC day
  and a month the last 30 days, which may differ from a provider's own reset.
- Rotation does not skip a provider because Clover's count reached a listed
  limit; it waits for the provider to refuse.

## Coding tools: limits to revisit

Recorded 2026-12-01. Tick one off when it is built or checked.

Safety
- [ ] No sandbox: an allowed command can do anything you can, network included.
- [ ] Command output, secrets in it included, is saved in the chat file and sent
  to the provider.
- [ ] *Full access* also skips approval for MCP tools and skill scripts.

Features
- [ ] No plan mode.
- [ ] No *Auto* mode (T3's relies on the provider judging each action).
- [ ] No list of read-only commands: *Supervised* asks about every command.
- [ ] No diff view or undo of file changes.
- [ ] One project folder for the whole app, not one per chat.
- [ ] The model is not woken when a background command ends; it is told on your
  next prompt.
- [ ] A mode change applies from the next prompt, not the running turn.
- [ ] The compact (tray) chat has no folder or mode picker.

Platforms
- [ ] Windows: Stop ends `cmd.exe` but not what it started, and error output is
  not captured.
- [ ] Windows and Linux: the process code type-checks but has not run.

Not verified
- [ ] No real model has used the tools, only the mock provider.
- [ ] Memory and speed with the tools were not measured (binary: +32 KB).
- [ ] The folder, mode and command controls were seen only in offscreen
  screenshots, not clicked in a real window.

## Not implemented

- MCP: resources, prompts, sampling, and OAuth for remote servers (a bearer
  token works).
- Chat: pasting a picture from the clipboard, editing an earlier
  message, chat renaming,
  export, syntax highlighting, clickable links, several turns at once.
- Providers whose URL needs an account id (such as Cloudflare Workers AI) are
  not in the app's list; add them with *Add your own endpoint*.
- Providers with their own protocol only (no OpenAI-compatible API).
- Consumer OAuth other than OpenRouter's (see `providers.md`).
- T3 Code features that belong to coding on a repository (diffs, terminals,
  branches, the right panel) are not reproduced; its shell, sidebar, timeline,
  composer, approvals, settings navigation and command palette are.
- Packaging for Linux and Windows, an app icon, notarisation, updates.

## Known rough edges

- A command that leaves its process group (`setsid`) survives Stop, and can
  delay quitting while it holds the output open.
- Stopping a turn while an MCP tool runs takes effect when the tool returns
  (at most 120 s); quitting waits for it too.
- Inside an answer, blocks more than half a window out of view are not built
  either, so screen readers do not see them until scrolled near. A long
  answer's first frame still builds all of it.
- Display equations are typeset by RaTeX; math inside a line of text becomes
  Unicode (`π/3`, `x²`). Chemistry (`\ce`) is not built in. A formula RaTeX
  panics on is shown as its source; a stack overflow or running out of memory
  inside it would still close the app.
- Building needs Rust (`cargo`, and `rustup target add` to cross-build); only
  the macOS x86_64 build has been tried.
- Diagrams (Mermaid) and code are shown as plain code, without highlighting.
- A link cannot be clicked in the text: its address is listed under the block.
  Images are not fetched, and raw HTML other than `<br>` is shown as text.
- `\(…\)` inside an indented (unfenced) code block is rewritten as `$…$`.
- A newly typed key stays in the text field's undo memory until the app quits.
- Changing the tray setting needs a restart.
- On this Intel Mac, nanoui's offscreen Metal capture produces blank pictures
  (its own examples too); the window itself draws correctly. Screenshots are
  taken with the portable renderer.

- Answers far out of view are not built (see `performance.md`), so screen
  readers and the interface tree do not see their text until scrolled near.
  After a font or appearance change their kept height is stale until then.

- Attached files (up to 5; 200 KB of text or 4 MB per picture) are stored
  inside the chat's file and held in memory while the chat is open. They have
  been tested against the local mock only; whether a given model accepts
  pictures is up to the provider. The tray popover takes dropped files but has
  no attach button.
- Reasoning effort is sent as `reasoning_effort`; a provider that rejects it is
  asked again without. Not tried against a real provider.
- Drafts and a queued prompt are kept in memory and lost on quit.

- **Voice input has not been run end to end**: recording, the downloaded
  engine and both models are untested. Verified: downloads (resume, redirect,
  checksum, and the real hosts), and the worker process's protocol and exit.
- Voice input is macOS only and takes at most 30 s at a time. The system
  recogniser and the online service have also not been run for real (the online
  request is tested against a local mock). There is no separate choice for a
  local install, though a local server with the same API can be entered as the
  online service's address.
  It has no microphone chooser and shows no input level.

## Upstream opportunities (nanoui)

- Choice of GPU: on a dual-GPU Mac the default wakes the discrete GPU, whose
  first command queue once took 720 ms. Always using the integrated one started
  about 3× faster but cost memory and frame-time tail (see `performance.md`).
- Precompiled Metal shaders: isolated warm library/pipeline timing improved by
  about 1.7 ms; not integrated. A controlled cold whole-app comparison remains
  necessary before patching the renderer (see `performance.md`).
- Make WebKit linking optional, so apps need not remove it themselves.
- A 512 KB zero-filled thread-local block is reserved per thread.

## Streaming review follow-up (2026-12-01)

Streaming now has explicit event, response and queue resource limits; exceeding
one reports a failure rather than permitting indefinite growth. See
`docs/performance.md` for values and ownership details. HTTP connection reuse is
verified against a loopback keep-alive server, not authenticated providers.
Persistence now syncs files and containing directories on macOS, but power-loss
fault injection and drive-cache guarantees remain unverified. The compact
Markdown tree copy remains intentional after direct parsing increased retained
memory in the benchmark.

Malformed provider JSON is a recoverable request failure, not a panic. The
worker catches it and reports an invalid-response message; partial text is
retained as an incomplete answer. An integration regression sends malformed
streams before and after text, then verifies a valid turn succeeds using the
same engine. This verifies that error path, not immunity from unrelated native
crashes or memory-safety bugs.
