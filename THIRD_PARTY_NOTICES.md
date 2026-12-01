# Third-party material in Clover

- **nanoui** (MIT), https://github.com/justrach/nanoui — the UI toolkit, linked
  into the program. Its own notices cover material from mygo (MIT), GPUI
  (Apache 2.0), gpui-motion (MIT) and GPUI Kit (Apache 2.0).
- **md4c** (MIT, Copyright © 2016-2026 Martin Mitáš),
  https://github.com/mity/md4c — the Markdown parser, linked into the program.
- **sherpa-onnx** (Apache 2.0, Copyright Xiaomi Corporation),
  https://github.com/k2-fsa/sherpa-onnx — its C header (`vendor/sherpa-onnx/`)
  is used at build time. The libraries (with ONNX Runtime, MIT) and the speech
  models (Moonshine Tiny English and Whisper Tiny, both MIT) are not shipped;
  Clover downloads them only when asked to.
- **RaTeX** (MIT, Copyright erweixin), https://github.com/erweixin/RaTeX — the
  math layout, linked into the program with the Rust crates it depends on.
- **KaTeX fonts** (SIL Open Font License 1.1), as distributed with RaTeX, whose
  `licenses/KaTeX-fonts-NOTICE.txt` has their copyright.
- **Geist, Geist Mono, Geist Serif, Geist Pixel** by Vercel, SIL Open Font
  License 1.1 (`assets/fonts/OFL.txt`), subset for Clover.
- **T3 Code** (MIT), https://github.com/pingdotgg/t3code — layout, colors and
  interaction were studied and re-created natively; no code is included.
- The provider database is compiled from the repositories listed in
  `docs/providers.md`; each entry keeps its sources.
