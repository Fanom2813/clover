# Performance

Machine: MacBook Pro, 6-core Intel i7 2.2 GHz, 16 GB, Intel UHD 630 + Radeon
Pro 555X, macOS 15.7.9, Zig 0.17.1. Measured 2026-12-01. The machine was in use
and sometimes heavily loaded, so timings are given as ranges across runs.

## Size

| Build (`-Doptimize=`) | macOS x86_64 binary |
|---|---:|
| `small` (release) | 2,033,776 bytes (`Clover.app` 2.0 MB) |
| `fast` (before later changes) | 3,274,104 bytes |
| `safe` (before later changes) | 3,483,822 bytes |

`small` cross-builds: Linux x86_64 1.89 MB, Linux aarch64 1.71 MB, Windows
x86_64 1.96 MB, macOS aarch64 2.05 MB (not run). About 256 KB of each is the
seven Geist subsets (`tools/subset_fonts.sh`). Only system frameworks are
linked; WebKit is not.

## Start and memory (release app, real window)

`tools/startup.swift`: launch to first visible window; footprint 3 s later.

| | window visible | footprint |
|---|---|---|
| Clover, `small` | 1.5–1.8 s (3.5 s on a loaded machine) | 16–22 MB |
| Clover, `fast` | 1.9 s | 20.5 MB |
| nanoui's counter example, for comparison | 1.7 s | 17 MB |

Idle: 0.0 % CPU in `ps`; CPU time grew 0.02 s over 10 s. Resident set about
50 MB, which counts shared system frameworks.

Where start time goes (instrumented `small` build): reading Clover's data and
registering fonts, under 30 ms; creating the AppKit application, 0.25–0.4 s;
creating the window and Metal renderer, about 1.4 s; the tray, 10–50 ms. A
sample showed about 0.2 s of main-thread CPU in AppKit and window setup; much of
the rest is waiting. See *Upstream opportunities* in `limitations.md`.

## Work (`CLOVER_BENCH=1 zig build test -Doptimize=… -Dshots=true`)

| | `small` | `fast` |
|---|---|---|
| Load a 2,000-message chat | 10–15 ms | 8–9 ms |
| Memory it holds | 2.0 MB | 2.0 MB |
| Build, lay out and paint a frame of it | 1.6–2.8 ms | 1.4–1.5 ms |
| Parse one streamed chunk | 1.9–3.1 µs | 1.5–1.6 µs |
| Search 138 providers by name | 7–13 µs | 3 µs |

The frame figure is the CPU side in nanoui's Tester, not GPU presentation. A
heavily loaded run gave figures about four times higher and is not shown.

`small` is the release choice: 1.2 MB smaller, started no slower, and a frame
stays far inside a 60 Hz budget.

## Memory over long use

- Only the open conversation is in memory; opening another frees it.
- A chat draws its latest 40 messages; earlier ones on request.
- Stream parsing reuses a 1 KB scratch arena: 100,000 chunks held 1.4 MB for
  488 KB of text, all freed when the turn ends.
- The chat list and model list build only visible rows.
- Tests run under Zig's leak-checking allocator.

### Soak run (release app, real window, local mock provider)

100 turns in a row, each streaming 300 chunks of Markdown into one chat:

| Turns | 0 | 10 | 50 | 100 |
|---|---|---|---|---|
| Footprint | 17 MB | 19 MB | 20 MB | 21 MB |

CPU time grew by 1.7 s over the 100 turns (about 17 ms each), then 0.0 % idle.
With the compact tray window opened as well, 24 MB. The mock answers as fast
as it can, so this is not a measurement of hours of use.

### Low-power GPU experiment (rejected)

A copy of nanoui outside the project was patched to take Metal's low-power
device instead of the system default. Same app, interleaved runs of 9 on a
quieter machine (load average 3–7); medians per round:

| | round 1 | round 2 | round 3 | slowest run | footprint |
|---|---|---|---|---|---|
| current | 944 ms | 920 ms | 786 ms | 1038 ms | 15.0–15.2 MB |
| patched | 321 ms | 274 ms | 259 ms | 388 ms | 15.5–15.6 MB |

About three times faster to a visible window here. It also shows the
1.5–1.8 s in the table above was inflated by load.

Rendering was then measured in the real window, using scratch `small` builds
with a temporary hook that sent turns to a local mock, on the internal display.
Frame times (`NANOUI_FRAMES`): two runs each of about 1,200 frames.

| Streaming | current | patched |
|---|---|---|
| CPU per frame, p50 / p99 | 3.0–3.2 / 6.8–7.0 ms | 3.3–3.4 / 6.6–7.1 ms |
| GPU per frame, p50 | 4.7 ms | 4.8–5.1 ms |
| GPU per frame, p99 / max | 5.0 / 5.1 ms | 15–16 / 23–31 ms |
| Frames with GPU time over 16.7 ms | 0 | 4–8 |
| Footprint over 45 turns and idle, to 140 s (one run) | 26–29 MB | 58–61 MB |

The patch starts faster but has a longer GPU tail and about twice the footprint
once rendering (which did not keep growing), so it was not applied. Part of the
footprint difference may be that integrated-GPU memory counts in the process
and discrete video memory does not; this was not verified. Not measured:
scrolling, power, or an external display.

## Long chats and per-thread memory (later the same day)

**Off-screen answers are no longer laid out.** Layout cost grew with every
answer in a chat. An answer more than a window's height out of view now keeps
only its measured height. Release `small`, real window, 15 turns streamed into
one chat; medians over the last fifth of frames, two runs before and three
after:

| | before | after |
|---|---|---|
| Layout per frame | 3.0–3.1 ms | 0.96–0.98 ms |
| Build per frame | 0.87–0.91 ms | 0.39–0.44 ms |
| CPU per frame, p99 over the whole run | 6.8–7.0 ms | 2.7–2.8 ms |
| Boxes in the frame | about 1,010 | 329 |
| Footprint | 28–29 MB | 26 MB |

In the headless benchmark a frame of the 2,000-message chat fell from
1.09–1.16 ms to 0.68–0.71 ms (`small`). The tables above predate this.

**No alternative signal stack in stripped builds.** Zig reserves one per
thread. Setting `signal_stack_size = null` took the idle footprint from
21–22 MB to 21 MB in four paired starts (about 0.3 MB less in large
allocations). nanoui's separately compiled runtime still reserves its own.
Code size did not change; the release binary is 1,999,861 bytes.

## Motion

Short springs for entrances and button presses (`src/ui/anim.zig`). After
adding them: release binary 2,003,994 bytes (+4 KB); idle 0.0 % CPU with no
CPU time gained over 10 s; 15 MB footprint just after start. A test checks that
a settled screen asks for no more frames. The waiting indicator redraws six
times a second (stepped, as T3 Code's), not every frame. Frame times during animations were
not measured.

## Choices measured

| Experiment | Result |
|---|---|
| libcurl at run time vs `std.http.Client` (minimal program) | 121 KB vs 498 KB; peak footprint 2.5 vs 1.9 MB |
| Unlinking WebKit | no WebKit load at launch; size unchanged |
| Tighter font subsets | −41 KB |
| `unwind_tables = .none` | −4 KB, not taken (crash traces) |
| `omit_frame_pointer`, no error tracing | +82 KB, not taken |
| dead-strip, section GC | no change |
| LTO | unavailable with this linker |

## Open

Startup is the largest remaining cost. Not yet tried: a precompiled Metal
library, and profiling GPU frame time and memory while scrolling in the real
window.

## Coding tools

Coding tools (2026-12-01, macOS x86_64, `-Doptimize=small`): the binary grew
4,652,177 → 4,685,025 bytes (+32 KB). Memory and speed were not measured.
