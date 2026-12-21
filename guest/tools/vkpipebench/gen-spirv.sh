#!/bin/sh
# Regenerates bench_spirv.h from bench.vert/bench.frag (needs glslc; build-time only).
set -eu
cd "$(dirname "$0")"
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
glslc --target-env=vulkan1.1 -O bench.vert -o "$t/v.spv"
glslc --target-env=vulkan1.1 -O bench.frag -o "$t/f.spv"
python3 - "$t" <<'PY'
import struct, sys
t = sys.argv[1]
out = ["/* Generated from bench.vert and bench.frag by glslc (shaderc, Homebrew,",
       " * build-time only): glslc --target-env=vulkan1.1 -O <src> -o x.spv.",
       " * Regenerate with ./gen-spirv.sh after editing the shaders. */"]
for name, f in (("vert_spv", "v.spv"), ("frag_spv", "f.spv")):
    b = open(f"{t}/{f}", "rb").read()
    w = struct.unpack("<%dI" % (len(b) // 4), b)
    out.append("static const uint32_t %s[] = {" % name)
    for i in range(0, len(w), 8):
        out.append("   " + ", ".join("0x%08x" % x for x in w[i:i + 8]) + ",")
    out.append("};")
open("bench_spirv.h", "w").write("\n".join(out) + "\n")
PY
echo "wrote bench_spirv.h"
