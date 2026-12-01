# Architecture and decisions

## Layout

```
src/main.zig        windows, tray, wake-ups from other threads
src/app.zig         application state and actions (no drawing)
src/tasks.zig       background work: model discovery, sign-in, MCP test
src/ui/             views only; they call App
src/chat/           one turn on its own thread: rotate, stream, run tools
src/agent/          the project-folder tools, permission modes, command processes
src/core/           config, history, usage, router, registry, HTTP, secrets, OAuth
src/providers/      the wire protocol and rate-limit headers
src/cli/            installed agents (claude, codex, opencode)
src/mcp/ src/skills/
src/platform/       Keychain, Credential Manager, Secret Service
src/catalog/        the provider database compiled in (generated)
```

Dependencies point downwards: `ui` → `app` → `chat` → `core`. Everything below
`ui` is tested without a window.

## Threads

The UI thread owns all application state. A turn runs on one thread with a copy
of what it needs; it talks back only through `chat/events.zig`'s queue, whose
first item wakes the main loop. The router and usage ledger, read by both, have
locks. One turn runs at a time, shared by the main window and the tray chat.

## Decisions

| Choice | Over | Why |
|---|---|---|
| Zig 0.17 + nanoui | — | Required by the project (`AGENTS.md`). nanoui draws native UI with Metal/CoreText, its CPU renderer on Windows, OpenGL on Linux. |
| System libcurl / WinHTTP | `std.http.Client` | A minimal HTTPS program was 121 KB with libcurl loaded at run time against 498 KB with Zig's client, at similar memory. The system also brings proxies and its certificate store. |
| JSON-lines files | SQLite | The data is a few documents and append-only chats. Appending a line needs no engine, adds no size and survives a torn write (that line only is lost). Chat titles are read from each file's first line; only the open chat is in memory. |
| Provider catalog as `.zon` compiled in | JSON read at start | No parsing or heap at start; searching 138 providers takes microseconds. |
| One OpenAI-compatible adapter | one per vendor | Every callable catalog entry speaks Chat Completions. Differences (error shapes, `stream_options`, tool refusal, quota headers) are handled in `src/providers/` and the engine. |
| WebKit unlinked | nanoui's default | nanoui links it for optional web pages Clover never makes. `build.zig` removes it; `tools/bundle.sh` fails if it returns. |
| `small` release builds | `fast` | 2.0 MB against 3.3 MB; see `performance.md`. |

## Rotation

Candidates are the connected providers in your order, each with up to three
free chat models (or the one you chose). On `openrouter` and `kilo-code` only
`:free` models are picked automatically.

| Response | Effect |
|---|---|
| 401/403, or an "API key" error | provider blocked until its key changes |
| 402 | provider rests 6 hours |
| 429 | rests for `Retry-After`, else an increasing backoff |
| 429 "Provider returned error" (a gateway's upstream) | that model rests the same way; the provider's other models are tried |
| 404/410, "model not found" | that model rests 1 hour |
| 5xx, network | provider rests with backoff, up to 10 minutes |
| other 400/413/422 | next candidate; no penalty |

When every candidate has failed and a 429, 5xx or network error was among the
reasons, those requests are retried up to 4 times, waiting 2, 4, 8 and 16 s, or
`Retry-After` if that is longer. A `Retry-After` over 60 s is not waited for.
Stop ends the wait. **Retry** on a failed turn clears every rest and asks again
without removing messages, so finished tool calls are not run twice.

A provider whose headers said nothing is left is skipped until its reset. If an
answer breaks off after text appeared, it is kept and marked in a notice, not
silently regenerated elsewhere.

## Security

- Secrets are only in the OS store; there is no file fallback. Config holds
  names, never values.
- Requests go only to `https` (or `http` on loopback); redirects are not
  followed; header values with line breaks are refused.
- Provider error text is scrubbed of the key before display or storage.
- MCP tools and skill scripts need approval (once, or for the tool until quit),
  except in *Full access* mode.
  Servers are started without a shell; their stderr is discarded.
- Skill file reads and scripts cannot leave the skill's folder, links included.
- OAuth uses PKCE, a loopback listener and a `state` check.

## Coding tools

T3 Code runs no tools itself: the Codex and Claude programs do, and it shows
their approvals and background work. Clover talks to plain model APIs, so
`src/agent/` does the work: `bash`, `bash_output`, `bash_stop`, `read_file`,
`write_file`, `edit_file`, offered only when a project folder is open.

| Mode | Asks before |
|---|---|
| Supervised (default) | every command, every change, reads outside the folder, MCP tools, skill scripts |
| Auto-accept edits | the same, but not ordinary changes inside the folder |
| Full access | nothing |

- Paths are resolved through links before the question is asked. Changes to
  `.git`, shell profiles, agent settings and the like are asked about even when
  edits are accepted.
- There is no list of "safe" commands: a shell line cannot be judged reliably
  from its text. "Allow for session" covers that exact line.
- T3 Code's *Auto* mode relies on the provider judging each action; these APIs
  offer no such thing, so it is left out.
- A command is a process group with one reader thread and at most 32 KB of
  output kept. The turn waits 120 s (the model may ask up to 600); then, or when
  you press *Move to background*, it carries on alone. Stop ends the command
  being waited on, not background ones; quitting ends all. At most 8 run at once.
- Nothing polls while idle: output wakes the interface, coalesced to one wake
  per redraw.

## Installed agents

`src/cli/` runs Claude Code, Codex, opencode and fx (`fx acp`) as providers. Each speaks its
own line-delimited JSON, driven directly from Zig (no SDK, no Node code of
ours): `claude -p` stream-json, `codex app-server`, `opencode acp`.

- **One process** (`keeper.zig`), however many chats. Kept while in use, closed
  after 2 idle minutes, on a failure, on disconnecting or on quit. Codex and
  opencode change thread or session inside it and let the previous one go.
  Claude Code holds one conversation, so another chat restarts it. Model and
  permission mode change in place; Stop interrupts and keeps the process
  (killed only if it has not given up in 5 s). A later start resumes the
  agent's own session.
- **Only Clover's MCP servers and skills.** The user's are switched off for
  these runs: Claude Code by `--safe-mode` (without MCP servers) or its
  separate off-switches (with them), and only the tools the work needs; Codex
  by `--disable` for apps, plugins, hooks and the like, its own MCP servers
  disabled by name, and skill instructions off; opencode by an empty settings
  directory (`agent-config/` in the data folder) and its skill tool denied.
  Clover's servers are passed in (secrets in the environment or down the pipe,
  never in arguments) and ask like any other tool. Clover's skills are named in
  the instructions, to be read as files, when a project is open.
- **Only what is new is sent**, including what other providers answered in
  between. If the chat was edited or cut, the folder changed, or the agent will
  not resume, a new session gets the whole transcript. Pictures are not passed.
- Session ids are in `agents/<chat>.json`, with a hash of what they have seen.
- T3 Code, which this follows, also keeps sessions 2 minutes and resumes them
  (`ProviderSessionManager.ts`).
- **Permissions** follow Clover's mode; their questions appear in Clover's
  approval dialog, and in *Full access* Clover answers yes. Without a project
  folder they run in an empty directory with their own tools refused.
- **Limits** reported by `claude` and `codex` (share of plan windows used) are
  shown on Usage, and a full window is skipped until its reset.
- Not used: `codex exec` / `opencode run` (no way to ask back), and
  `opencode run`'s shared background service.

## Voice input

Off by default and nothing for it is shipped. In `src/speech/`, `catalog` pins
each download to a release and SHA-256, `download` resumes into a `.part` file,
and `record` writes a 16 kHz WAV with AVFoundation, loaded on first use. The
model is held by a second Clover process (`--speech-worker`) that opens
sherpa-onnx at run time. That process ends after 30 minutes idle or when Clover
goes, which returns all the model's memory.

### Streaming/persistence review, 2026-12-01

libcurl handles are exclusively checked out of a four-slot idle pool and reset
before return, retaining connection caches without retaining request options.
The UI event queue coalesces adjacent deltas, recycles batch storage and exposes
resource failures. Markdown caches verify source/window identity and retain
completed-piece references per view. Conversation truncation builds a fresh
arena and commits it only after writing the retained history. Chat metadata
updates use reusable in-memory rows instead of rescanning the history directory
on each turn. Resource limits, durability tradeoffs and rejected experiments
are recorded in `docs/performance.md`.


Streaming answer buffers grow using the parent allocator so replaced buffers
can be reclaimed; final records remain arena-owned. Scratch JSON allocations
are reused per event. `zig build bench` isolates this path and counts allocation
operations/bytes without UI or providers. The separate Metal experiment remains
a development tool and does not modify nanoui or application packaging.
