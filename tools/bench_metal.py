#!/usr/bin/env python3
"""Compare nanoui source/library loading on macOS; no Clover window is measured."""
from pathlib import Path
import json
import statistics
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
sources = list((root / "zig-pkg").glob("nanoui-*/src/ui"))
if len(sources) != 1:
    raise SystemExit("Expected one fetched nanoui dependency in zig-pkg; run zig build first")
out = Path(tempfile.mkdtemp(prefix="clover-metal-"))
shader = out / "shader.metal"
shader.write_text("".join((sources[0] / name).read_text() for name in
                          ["shader.metal", "glass.metal", "texture_post.metal"]))
subprocess.run(["xcrun", "-sdk", "macosx", "metal", "-c", str(shader), "-o", str(out / "shader.air")], check=True)
subprocess.run(["xcrun", "-sdk", "macosx", "metallib", str(out / "shader.air"), "-o", str(out / "shader.metallib")], check=True)
subprocess.run(["swiftc", "-O", str(root / "tools/metal_bench.swift"), "-o", str(out / "bench")], check=True)
rows = []
for repeat in range(8):
    for mode in (["source", "library"] if repeat % 2 == 0 else ["library", "source"]):
        filename = "shader.metal" if mode == "source" else "shader.metallib"
        result = subprocess.run([str(out / "bench"), mode, str(out / filename)], capture_output=True, text=True, check=True)
        print(result.stdout, end="", flush=True)
        fields = dict(field.split("=", 1) for field in result.stdout.split()[1:4])
        rows.append({"repeat": repeat, "mode": mode, **{k: float(v) for k, v in fields.items()}})
(out / "results.json").write_text(json.dumps(rows, indent=2) + "\n")
for mode in ["source", "library"]:
    values = [row["total_ms"] for row in rows if row["mode"] == mode and row["repeat"] > 0]
    print(f"{mode} warm total median_ms={statistics.median(values):.3f}")
print(f"Artifacts: {out}; first pair is excluded from warm medians, not a controlled cold-start comparison.")
