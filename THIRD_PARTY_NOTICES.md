# Third-party material in Clover

- **nanoui** (MIT), https://github.com/justrach/nanoui — the UI toolkit, linked
  into the program. Its own notices cover material from mygo (MIT), GPUI
  (Apache 2.0), gpui-motion (MIT) and GPUI Kit (Apache 2.0).
- **sherpa-onnx** (Apache 2.0, Copyright Xiaomi Corporation),
  https://github.com/k2-fsa/sherpa-onnx — its C header (`vendor/sherpa-onnx/`)
  is used at build time. The libraries (with ONNX Runtime, MIT) and the speech
  models (Moonshine Tiny English and Whisper Tiny, both MIT) are not shipped;
  Clover downloads them only when asked to.
- **Geist, Geist Mono, Geist Serif, Geist Pixel** by Vercel, SIL Open Font
  License 1.1 (`assets/fonts/OFL.txt`), subset for Clover.
- **T3 Code** (MIT), https://github.com/pingdotgg/t3code — layout, colors and
  interaction were studied and re-created natively; no code is included.
- The provider database is compiled from the repositories listed in
  `docs/providers.md`; each entry keeps its sources.
