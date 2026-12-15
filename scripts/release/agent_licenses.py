#!/usr/bin/env python3
"""Collects the licences of what ships inside the guest agent's Windows exes
(seemless-agent-svc.exe, seemless-agent.exe, seemless-tools-setup.exe), for
the release's third-party notices (owner, 2026-12-15: the release bundles
the guest tools).

    scripts/release/agent_licenses.py <out-dir>

Writes into <out-dir>:
  rust-crates.md      every crates.io crate linked into the exes (normal
                      dependencies of svc, session and tools-setup for
                      aarch64-pc-windows-gnullvm, proc-macro crates left
                      out), with its licence expression and licence files
  rust-std/           the Rust standard library's licence texts (the pinned
                      toolchain's share/doc/rust/licenses: MIT, Apache-2.0)
  llvm-mingw/         LLVM-MinGW's LICENSE.TXT and the mingw-w64 runtime's
                      COPYING.MinGW-w64-runtime.txt (statically linked)

THIRD_PARTY.md's "Shipped in Seemless.app" rows point at these files, so a
missing one fails gen_notices.py. Run from package-release.sh.
"""
import glob
import json
import os
import subprocess
import sys

TARGET = "aarch64-pc-windows-gnullvm"
ROOTS = {"svc", "session", "tools-setup"}


def main(argv):
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    out = os.path.realpath(argv[1])
    repo = os.path.realpath(os.path.join(os.path.dirname(__file__), "..", ".."))
    agent = os.path.join(repo, "guest", "agent")
    cargo = os.path.expanduser("~/.cargo/bin/cargo")
    if not os.path.exists(cargo):
        cargo = "cargo"
    meta = json.loads(subprocess.check_output(
        [cargo, "metadata", "--format-version", "1", "--filter-platform", TARGET, "--locked"], cwd=agent))
    packages = {p["id"]: p for p in meta["packages"]}
    nodes = {n["id"]: n for n in meta["resolve"]["nodes"]}

    def is_proc_macro(p):
        return any("proc-macro" in t["kind"] for t in p["targets"])

    seen, stack = set(), [pid for pid, p in packages.items() if p["name"] in ROOTS and p["source"] is None]
    if len(stack) != len(ROOTS):
        raise SystemExit(f"agent_licenses: workspace crates {sorted(ROOTS)} not all found")
    while stack:
        pid = stack.pop()
        if pid in seen:
            continue
        seen.add(pid)
        for dep in nodes[pid]["deps"]:
            if not any(k["kind"] is None for k in dep["dep_kinds"]):
                continue  # build- or dev-only
            if is_proc_macro(packages[dep["pkg"]]):
                continue  # runs in the compiler, not in the exe
            stack.append(dep["pkg"])

    crates = sorted((packages[p] for p in seen if packages[p]["source"] is not None),
                    key=lambda p: (p["name"], p["version"]))
    os.makedirs(out, exist_ok=True)
    lines = ["# Rust crates in the Seemless guest agent\n",
             "Linked into `Resources/guest-tools/agent/*.exe` (Windows programs that run in the "
             "VM). Each crate keeps its own licence; the texts it ships follow its entry.\n"]
    for p in crates:
        d = os.path.dirname(p["manifest_path"])
        files = sorted(f for f in os.listdir(d)
                       if f.upper().startswith(("LICENSE", "LICENCE", "COPYING", "UNLICENSE", "COPYRIGHT"))
                       and os.path.isfile(os.path.join(d, f)))
        lic = p.get("license") or "see licence file"
        lines.append(f"## {p['name']} {p['version']}\n")
        lines.append(f"Licence: {lic}. Source: {p.get('repository') or 'https://crates.io/crates/' + p['name']}\n")
        if not files:
            lines.append("(The crate ships no licence file; the standard texts are in `rust-std/`.)\n")
        for f in files:
            text = open(os.path.join(d, f), encoding="utf-8", errors="replace").read().rstrip()
            lines.append(f"### {f}\n\n```\n{text}\n```\n")
    with open(os.path.join(out, "rust-crates.md"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")

    sysroot = subprocess.check_output([os.path.expanduser("~/.cargo/bin/rustc") if os.path.exists(os.path.expanduser("~/.cargo/bin/rustc")) else "rustc",
                                       "--print", "sysroot"], cwd=agent, text=True).strip()
    std = os.path.join(out, "rust-std")
    os.makedirs(std, exist_ok=True)
    for name in ["MIT.txt", "Apache-2.0.txt"]:
        src = os.path.join(sysroot, "share", "doc", "rust", "licenses", name)
        if not os.path.isfile(src):
            raise SystemExit(f"agent_licenses: {src} missing")
        with open(src, "rb") as a, open(os.path.join(std, name), "wb") as b:
            b.write(a.read())

    mingw = sorted(glob.glob(os.path.join(repo, "build", "toolchains", "llvm-mingw-*")))
    if not mingw:
        raise SystemExit("agent_licenses: no LLVM-MinGW in build/toolchains")
    dst = os.path.join(out, "llvm-mingw")
    os.makedirs(dst, exist_ok=True)
    for rel in ["LICENSE.TXT", "aarch64-w64-mingw32/share/mingw32/COPYING.MinGW-w64-runtime.txt"]:
        src = os.path.join(mingw[-1], rel)
        if not os.path.isfile(src):
            raise SystemExit(f"agent_licenses: {src} missing")
        with open(src, "rb") as a, open(os.path.join(dst, os.path.basename(rel)), "wb") as b:
            b.write(a.read())
    print(f"agent licences: {len(crates)} crates, Rust std, LLVM-MinGW -> {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
