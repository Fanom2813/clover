# Clover

A native desktop AI app, written in Zig, that puts the free AI providers you
have access to behind one chat and moves to the next when one runs out. Its
interface follows T3 Code, drawn with [nanoui](https://github.com/justrach/nanoui):
no Electron, no web view, no bundled runtime.

## Build

Needs Zig 0.17 (and the Xcode command line tools on macOS).

```sh
zig build run                   # debug build
zig build -Doptimize=small      # release build, zig-out/bin/clover
sh tools/bundle.sh              # macOS: zig-out/Clover.app
zig build test                  # unit, integration and interface tests
zig build bench -Doptimize=small # isolated stream timing and allocation benchmark
```

Cross-compile with `-Dtarget=x86_64-linux-gnu`, `-Dtarget=x86_64-windows-gnu`
and so on. At run time macOS needs nothing extra; Linux needs GTK, libcurl and,
for saving keys, libsecret with an unlocked keyring.

**Platform status:** built, tested and run on macOS 15 (Intel). Linux, Windows
and Apple Silicon builds compile but have **not been run** — see
[docs/limitations.md](docs/limitations.md).

## Use

1. **Providers**: choose one, paste its API key (or *Connect* for keyless ones,
   or *Sign in with OpenRouter*). Keys go only to the OS credential store.
   Installed `claude`, `codex`, `opencode` and `fx` appear there too: *Connect* one
   to use its own sign-in. Nothing of theirs runs between answers.
2. Chat. *Auto rotate* tries your providers in order; pin a model (and its
   reasoning effort) from the composer's model button when you want one in
   particular.
3. **Usage** shows what was spent against each free tier's listed limits, and
   what providers say is left.
4. **MCP servers**, **Skills** and **Agents** add tools and instructions.
5. **Project folder** (under the composer): the model can then read and edit files and run
   commands there. *Supervised* (the default) asks before each command and
   change, *Auto-accept edits* lets edits in the folder through, *Full access*
   asks nothing. Commands are **not sandboxed**.

Shortcuts (Ctrl on Linux and Windows): ⌘K search, ⌘N new chat, ⌘B sidebar,
Esc back. The menu-bar icon opens a compact chat. The window narrows to a
phone's width; there the sidebar slides over the chat instead.

`CLOVER_HOME` moves the data folder.

## Documentation

- [Architecture and decisions](docs/architecture.md)
- [Provider research](docs/providers.md)
- [Performance](docs/performance.md)
- [Limitations and open work](docs/limitations.md)
