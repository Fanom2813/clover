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

2026-12-01, `fast`, after the GPU-motion work (CPU renderer, `-Dportable=true`):
a whole frame of that chat rebuilt 0.48–0.49 ms (353 boxes); a frame while an
answer streams in 1.0–1.7 ms, flat as the answer grows to 26 KiB (finished
Markdown pieces are reused); 14–24 MiB peak for the whole test process.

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
a settled screen asks for no more frames.

2026-12-01: the spinner (an arc) and the breathing labels are turned by the
GPU (`spin`, `pulse`) on the last frame's geometry: nanoui's `redrawRetained`
records 0 ms of build, layout and paint for those frames; the view is rebuilt
only when something changes (text arriving, the clock's second, input). Every
screen at rest, at desktop and phone widths, asks for no frames at all (test).
That motion stuttered at about 1 fps until nanoui's pacing was patched
(`docs/nanoui-pacing.patch`; see `architecture.md`). In the real app,
`NANOUI_FRAMES=<file> zig build run` logs each frame's kind and its build,
layout and paint times; GPU time per retained frame was not measured here
(the sandbox has no Metal device).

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

Startup is the largest remaining cost. A precompiled Metal library has now
been measured in an isolated experiment (below), but not integrated or tested
against whole-app startup. Profiling GPU frame time and memory while scrolling
in the real window remains open.

## Coding tools

Coding tools (2026-12-01, macOS x86_64, `-Doptimize=small`): the binary grew
4,652,177 → 4,685,025 bytes (+32 KB). Memory and speed were not measured.

## Streaming and persistence review (2026-12-01)

The review preserves Zig/nanoui and the existing provider architecture.

- HTTP uses a pool of at most four idle libcurl easy handles. Handles are
  exclusively checked out, then reset before reuse; reset clears request state
  while retaining connections. A loopback integration test checks that two
  requests use one TCP connection and that POST/auth state does not leak into
  the next GET. Provider-side latency and idle-memory effects are not measured.
- Markdown tracks completed pieces per view/window. Unchanged pieces reuse
  their cache references; changed answers revisit their tail. Source comparisons
  still cost O(answer bytes), but repeated splitting and hashing of completed
  pieces are avoided. Cache hits verify source equality and window ownership.
- Parsing directly into persistent cache arenas was implemented and rejected:
  the math-x32 fixture retained 93,858 bytes versus 23,510 for the original
  compact tree. The compact tree copy stays deliberately. Source verification
  and document bookkeeping add memory of their own.
- Stream events coalesce adjacent text, recycle queue arrays and report
  allocation/limit failures. The producer queue stops accepting work at 4,096
  entries or 32 MiB of tracked arena capacity (a growth allocation may cross
  that threshold); an in-flight UI batch is separate. SSE lines/events are
  checked against 4 MiB before appending. An answer accepts at most 16 MiB of
  event payload bytes, including JSON overhead. These are explicit resource
  limits, not provider context-window claims.
- Malformed JSON is an error rather than silently omitted text. UI append
  failures stop the turn and report the error.
- Truncation constructs a fresh arena, writes the retained history, then swaps
  ownership. A regression test discards a 256 KiB answer and verifies that arena
  capacity drops by more than half. Failed pre-commit writes preserve the
  in-memory message list. Message copies no longer parse their serialized JSON.
- Atomic replacement uses unique, exclusively created temporary files, syncs
  their contents, renames, then syncs the containing directory on macOS.
  Completed-message appends take an advisory exclusive lock and sync too.
  This deliberately trades some write latency for persistence. Power-loss
  behavior is not fault-injection tested; this does not claim F_FULLFSYNC drive
  cache guarantees. A failure after rename can report an error even though the
  replacement is already visible.
- Chat metadata is scanned at startup/reconciliation. New messages update the
  cached row; creation/deletion update reusable row storage without rescanning
  every chat. Plain user messages serialize directly without a temporary copy.

Validation results and timing comparisons follow below. Tests are macOS only;
benchmark numbers are headless CPU measurements, not GPU or real-provider
latency measurements.

### Verification results

Original source was tested before edits, then reconstructed in a separate
`/tmp/clover-before-*` snapshot for a recorded baseline. Commands:

```
zig build test
zig build test -Dshots=true --summary all
zig build test -Doptimize=small -Dshots=true --summary all
CLOVER_BENCH=1 zig build test -Doptimize=small -Dshots=true -j1 --summary all
zig build -Doptimize=small
```

- Original release benchmark suite: 160 passed, 5 skipped (165 total).
- Updated debug suite: 175 passed, 8 skipped (183 total).
- Updated release suite without benchmarks: 175 passed, 8 skipped.
- Updated release suite with benchmarks: 178 passed, 5 skipped.
- Final macOS release executable: 4,849,025 bytes. No matching original
  executable size was collected for this review, so no size reduction is claimed.
- Isolated matching HTTP tests against the original and updated transports
  verified two accepted TCP connections before versus one after, including
  method/body/authorization isolation. Both isolated suites passed.

Recorded serial benchmark samples:

| CPU benchmark | Original | Updated samples |
|---|---:|---:|
| Load 2,000 messages | 7.6 ms | 10.8–12.5 ms |
| Frame of that chat | 0.86 ms | 1.11–1.37 ms |
| Parse a streamed chunk | 1.41 us | 1.82–2.21 us |
| 10,464-byte streamed Markdown, mean frame | 802–804 us | 734–1,299 us |
| Cached prose-x32 frame | 573–609 us | 562–909 us |

These runs were affected by machine load and overlapping build work during
parts of the session. Even the unchanged uncached parser baseline moved from
417 us to 384–728 us between runs. The slower samples are recorded, not
interpreted as proof of either improvement or regression; a repeatable isolated
performance comparison remains necessary before claiming an overall speedup.
The conversation arena sample was 2,226 KiB before and 2,320 KiB after; stream
assembly remained 1,455 KiB for 488 KiB of text. Cache/source bookkeeping and
up to four idle HTTP connection caches add memory; their real-window footprint
has not been profiled. The verified wins are connection reuse, bounded event
handling and reclamation of truncated messages, rather than an established
whole-app timing or memory reduction.


## Isolated stream storage and Metal experiments (2026-12-01)

`zig build bench -Doptimize=small` now builds only a standalone stream benchmark,
without compiling/running UI, agent, Rust math or network workloads. It warms up
once, then measures seven runs of 100,000 five-byte text chunks. Its allocator
wrapper reports successful allocation calls, successful resize/remap calls,
current requested bytes and peak requested bytes. It verifies all tracked
memory is released after every run. These counters do not measure allocator
metadata, transient memory inside realloc, RSS or physical footprint.

Growing answer text, reasoning and pending tool buffers now use the parent
allocator directly. Superseded buffers can be freed/remapped as they grow;
finalized call records/error text still use the answer arena and JSON parsing
still reuses scratch storage. Storage is freed at the end of the attempt;
there is no extra idle pool retaining large answers between turns.

For 500,000 bytes of accumulated text, same c_allocator instrumentation:

| Metric | Previous arena-backed arrays | Reclaimable arrays |
|---|---:|---:|
| Live/peak requested bytes at end of assembly | 2,247,984 | 592,815 |
| Successful allocation calls | 11 | 4 |
| Successful resize/remap calls | 0 | 18 |
| Median chunk time, median of four paired runs | 0.7605 us | 0.776 us |

Requested memory fell 73.6%. Allocation calls and resize calls are distinct;
this does not claim fewer total allocator operations. The roughly 2% timing
increase is recorded as a tradeoff, not a speedup. Paired run medians were
0.767/0.758/0.756/0.763 us before and 0.832/0.784/0.768/0.768 us after,
with order alternating. Existing UI benchmark memory reporting now includes
all answer buffers instead of looking only at the arena. A new regression
injects failure at every allocation in content/reasoning/tool-call assembly
and verifies cleanup under the testing allocator.

`python3 tools/bench_metal.py` runs a separate macOS experiment. It reads the
pinned nanoui shader sources without changing them, compiles an offline Metal
library, compiles a small Swift/Metal harness and alternates source/library
loading in eight pairs. Artifacts and JSON results are written to a reported
temporary directory. Requires Xcode's Metal tools and GPU access; adds no
application dependency or runtime. The harness creates the three base SDR
render pipelines, not a window or all of nanoui's rendering resources.

On the AMD Radeon Pro 555X, warm total library-plus-pipeline medians were
4.884 ms (source) and 3.160 ms (precompiled), excluding the first pair. An
initial exploratory source run took 1,493 ms and the subsequent first library
run 402 ms, but ordering and cache effects make that an uncontrolled cold
comparison. No cold-app startup improvement is claimed. Saving about 1.7 ms
warm does not currently justify patching/vendoring the pinned renderer, so
Clover's normal shader-loading path is unchanged. An upstream integration can
be reconsidered after a controlled app-level cold-start experiment.

Validation: debug and release suites both passed 178 tests with 8 skipped
(186 total); release executable built successfully. The isolated benchmark and
checked-in Metal experiment both ran successfully. Earlier whole-app startup
and footprint measurements have not been repeated for this change.

## Interface pass: motion, drawer, composer (2026-12-01)

Before (the previous commit, exported) and after, same machine, three runs
each of `CLOVER_BENCH=1 zig build test -Dportable=true -Doptimize=ReleaseSmall`
(the CPU renderer: Metal is not reachable from the sandbox these ran in):

| | before | after |
|---|---|---|
| Frame of the 2,000-message chat (build, layout, paint) | 0.82–0.83 ms | 0.62–0.80 ms |
| Memory the loaded chat holds | 2,320 KiB | 2,320 KiB |
| `ReleaseSmall` binary, unstripped build output | 4,849,025 B | 4,869,567 B (+20 KB) |

The loaders add no CPU work per frame: the spinner (`spin`) and the breathing
labels (`pulse`) are applied by the GPU to the retained frame, at display
rate and 24 Hz. The working row's clock rebuilds the view once a second while
a turn runs. A test checks that every new screen, at phone width and with the
drawer, settles with nothing animating, no frame requested (except a focused
field's caret) and nothing GPU-driven left running. Not measured here: GPU
time and footprint in a real window (needs a session with Metal).
