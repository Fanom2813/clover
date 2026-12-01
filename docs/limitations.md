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

## Not implemented

- MCP: resources, prompts, sampling, and OAuth for remote servers (a bearer
  token works).
- Chat: attachments and images, editing an earlier message, chat renaming,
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

- Stopping a turn while an MCP tool runs takes effect when the tool returns
  (at most 120 s); quitting waits for it too.
- An answer's inline Markdown covers bold, italic and code only.
- A newly typed key stays in the text field's undo memory until the app quits.
- Changing the tray setting needs a restart.
- On this Intel Mac, nanoui's offscreen Metal capture produces blank pictures
  (its own examples too); the window itself draws correctly. Screenshots are
  taken with the portable renderer.

- Answers far out of view are not built (see `performance.md`), so screen
  readers and the interface tree do not see their text until scrolled near.
  After a font or appearance change their kept height is stale until then.

## Upstream opportunities (nanoui)

- Choice of GPU: on a dual-GPU Mac the default wakes the discrete GPU, whose
  first command queue once took 720 ms. Always using the integrated one started
  about 3× faster but cost memory and frame-time tail (see `performance.md`).
- Compile the Metal library ahead of time instead of from source at launch.
- Make WebKit linking optional, so apps need not remove it themselves.
- A 512 KB zero-filled thread-local block is reserved per thread.
