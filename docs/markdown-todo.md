# Markdown and math: things to try later

Written 2026-12-01. Timings are from this Intel Mac under heavy load, release
`small`, in nanoui's Tester (no window, no GPU). Re-measure on a quiet machine:

    CLOVER_BENCH=1 zig build test -Doptimize=ReleaseSmall -Dshots=true

## Done, with measured effect

- Blocks out of view are not built: a 64-equation answer went from 17–21 to
  5–7.6 ms per frame, 8.6 KB of text from 7–9 to 4–4.5 ms.
- Parsed answers are kept while drawn: that text went from 2.6–3.2 to
  1.25–1.5 ms per frame.

## Speed

1. **First-frame hitch** (the worst left): 60–130 ms for a long math answer,
   as every block is built once to learn its height. Try estimated heights,
   building only near the screen. Watch for the scrollbar or text jumping.
2. **Prove or remove piece-wise parsing while streaming** (`Pieces`). One
   benchmark pass gained, the other lost. The benchmark also does not follow
   the newest text as the chat does; fix that first.
3. Cheaper equation drawing (each glyph is a box). Only if profiling asks.

## Memory

- Measure the whole app over a long session; not done.
- Selecting text builds every message and block.
- nanoui keeps its own text caches, and its frame arena keeps its largest size.
- Parsing 8.6 KB used up to 289 KiB of scratch; not re-measured since pieces.
- Kept layouts of a window that closes, or of a screen left for one without
  Markdown, are freed only when that window draws Markdown again.

## Features

- Code highlighting (small tokenizer before considering tree-sitter).
- Clickable links inside text (spans cannot be clicked today).
- Typeset inline math (it is Unicode text now).
- Chemistry (`\ce`): RaTeX's `mhchem` feature, at some size cost.
- Mermaid diagrams.
- Table columns sized to content.

## Verify

- How it looks with the native macOS renderer.
- Linux and Windows builds with Cargo; CI needs Rust.
- Binary size: split what RaTeX and its fonts add from other features.
