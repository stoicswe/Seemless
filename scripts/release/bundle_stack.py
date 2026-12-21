#!/usr/bin/env python3
"""Copy the host stack from build/prefix into a Seemless.app (WP8.1).

    python3 -I scripts/release/bundle_stack.py <prefix> <Seemless.app> [--seemlessctl <path>] [--helper <path>]... [--no-metal-shader-converter]

Layout (HostStack.Layout.appBundle in kit/Sources/SeemlessKit/QEMUCommand.swift):

    Contents/Helpers/      qemu-system-aarch64 qemu-img swtpm virgl_render_server [seemlessctl]
                           [seemless-finewine-runner]
    Contents/Frameworks/   every non-system dylib they load, plus the dlopened ones
    Contents/Resources/qemu/   firmware, option ROMs, keymaps (QEMU gets -L)

Every copied Mach-O is rewritten so it needs nothing outside the bundle:
install names become @rpath/<leaf>, executables get
LC_RPATH @executable_path/../Frameworks, dylibs get @loader_path, and any
rpath pointing at the build tree is removed. Leaf-name dlopen() (ANGLE's
libEGL from libepoxy, libdxmt-native from virglrenderer) searches the
caller's and the main executable's LC_RPATH, so no DYLD_* variable is needed
(entitled binaries ignore them anyway).

Every library must come from build/prefix (pinned sources,
scripts/build-deps.sh): a dependency resolving into Homebrew stops the
build. Writes nothing outside the bundle. scripts/release/audit-bundle.sh checks the
result.
"""
import hashlib
import os
import shutil
import subprocess
import sys

SYSTEM_PREFIXES = ("/usr/lib/", "/System/Library/")

# Executables copied into Contents/Helpers: (source relative to prefix, name).
HELPERS = [
    ("bin/qemu-system-aarch64", "qemu-system-aarch64"),
    ("bin/qemu-img", "qemu-img"),
    ("bin/swtpm", "swtpm"),
    ("libexec/virgl_render_server", "virgl_render_server"),
]

# Libraries loaded with dlopen (not in any load command), relative to prefix.
DLOPENED = [
    "ANGLE.xcarchive/Products/usr/local/lib/libEGL.dylib",     # libepoxy, by leaf name
    "ANGLE.xcarchive/Products/usr/local/lib/libGLESv2.dylib",  # libepoxy, by leaf name
    "lib/libdxmt-native.dylib",            # virglrenderer (Neptune DXMT backend), by leaf name
    "lib/libvkd3d-proton-d3d12.dylib",     # NPT_D3D12_LIBRARY_PATH (absolute)
    "lib/libvkd3d-proton-d3d12core.dylib", # vkd3d-proton d3d12 -> d3d12core
    "lib/libMoltenVK.dylib",               # vkd3d-proton, @loader_path/libMoltenVK.dylib; venus fallback (VKR_VULKAN_LIBRARY_PATH)
    "lib/libvulkan_kosmickrisp.dylib",     # venus default driver, VKR_VULKAN_LIBRARY_PATH (absolute; WP7.11)
]

# Apple's Metal Shader Converter (WP7.10b part 2, owner "Bundle it", docs/10
# Q14): DXMT's DXIL front end, dlopened from next to libdxmt-native.dylib.
# Copied verbatim and never relinked, thinned, stripped or re-signed (Apple's
# binary and signature, owner 2026-12-14); checked against the SHA-256 pinned
# in versions.lock (`metal-shader-converter`). Not built from source: the
# owner installs Apple's package.
METAL_SHADER_CONVERTER = "/usr/local/lib/libmetalirconverter.dylib"


def pinned_sha256(repo, name):
    for line in open(os.path.join(repo, "scripts", "versions.lock"), encoding="utf-8"):
        fields = line.split()
        if fields and fields[0] == name:
            return fields[-1]
    raise SystemExit(f"bundle_stack: {name} not in scripts/versions.lock")


def add_vendor_verbatim(src, fw_dir, sha256):
    if not os.path.isfile(src):
        raise SystemExit(f"bundle_stack: {src} missing: install Apple's Metal Shader Converter "
                         "(docs/release.md); the release bundles it (docs/10 Q14)")
    with open(src, "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
    if digest != sha256:
        raise SystemExit(f"bundle_stack: {src} has SHA-256 {digest}, versions.lock pins {sha256}")
    dest = os.path.join(fw_dir, os.path.basename(src))
    shutil.copy2(src, dest)
    return dest


# QEMU data files needed by the aarch64 virt machine we run (docs/02).
QEMU_DATA = [
    "edk2-aarch64-code.fd",  # UEFI firmware (pflash unit 0)
    "efi-virtio.rom",        # virtio-net-pci option ROM
    "keymaps",               # -k / VNC keymaps; small, kept for parity with the prefix
    "firmware",              # firmware descriptor JSON
]


def run(*args, check=True):
    return subprocess.run(args, check=check, capture_output=True, text=True).stdout


def is_macho(path):
    try:
        with open(path, "rb") as f:
            magic = f.read(4)
    except OSError:
        return False
    return magic in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xfe\xed\xfa\xcf")


def load_commands(path):
    """Return (install_id, [dependencies], [rpaths]) from otool -l."""
    out = run("otool", "-l", path)
    install_id, deps, rpaths = None, [], []
    cmd = None
    for line in out.splitlines():
        s = line.strip()
        if s.startswith("cmd "):
            cmd = s.split()[1]
        elif s.startswith("name ") and cmd in ("LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB", "LC_LAZY_LOAD_DYLIB"):
            deps.append(s[5:].rsplit(" (offset", 1)[0])
        elif s.startswith("name ") and cmd == "LC_ID_DYLIB":
            install_id = s[5:].rsplit(" (offset", 1)[0]
        elif s.startswith("path ") and cmd == "LC_RPATH":
            rpaths.append(s[5:].rsplit(" (offset", 1)[0])
    return install_id, deps, rpaths


def resolve(dep, source, source_rpaths, executable_dir):
    """Resolve a dependency path of `source` to a real file, or None if system."""
    if dep.startswith(SYSTEM_PREFIXES):
        return None
    loader_dir = os.path.dirname(source)
    candidates = []
    if dep.startswith("@loader_path/"):
        candidates.append(os.path.join(loader_dir, dep[len("@loader_path/"):]))
    elif dep.startswith("@executable_path/"):
        candidates.append(os.path.join(executable_dir, dep[len("@executable_path/"):]))
    elif dep.startswith("@rpath/"):
        leaf = dep[len("@rpath/"):]
        for rp in source_rpaths:
            rp = rp.replace("@loader_path", loader_dir).replace("@executable_path", executable_dir)
            candidates.append(os.path.join(rp, leaf))
        candidates.append(os.path.join(loader_dir, leaf))
    else:
        candidates.append(dep)
    for c in candidates:
        if os.path.exists(c):
            real = os.path.realpath(c)
            if real.startswith(("/opt/homebrew/", "/usr/local/")):
                raise SystemExit(f"bundle_stack: {source} links {dep} from Homebrew; the app ships only "
                                 "libraries built from pinned source (scripts/build-deps.sh)")
            return real
    raise SystemExit(f"bundle_stack: {source}: cannot resolve dependency {dep}")


def main(argv):
    if len(argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    prefix = os.path.realpath(argv[1])
    app = os.path.realpath(argv[2])
    extra_helpers = []
    if "--seemlessctl" in argv:
        extra_helpers.append((os.path.realpath(argv[argv.index("--seemlessctl") + 1]), "seemlessctl"))
    # --helper <path>: another of our executables for Contents/Helpers
    # (seemless-finewine-runner, WP6.9), under its own file name.
    for i, a in enumerate(argv):
        if a == "--helper" and i + 1 < len(argv):
            src = os.path.realpath(argv[i + 1])
            extra_helpers.append((src, os.path.basename(argv[i + 1])))

    contents = os.path.join(app, "Contents")
    helpers_dir = os.path.join(contents, "Helpers")
    fw_dir = os.path.join(contents, "Frameworks")
    data_dir = os.path.join(contents, "Resources", "qemu")
    lic_dir = os.path.join(contents, "Resources", "Licenses")
    for d in (helpers_dir, fw_dir, data_dir):
        shutil.rmtree(d, ignore_errors=True)
    for d in (helpers_dir, fw_dir, data_dir, lic_dir):
        os.makedirs(d, exist_ok=True)

    # (source real path, destination) for every Mach-O we copy.
    copied = {}      # source realpath -> dest path
    leaf_of = {}     # dest leaf -> source realpath (detect clashes)
    queue = []

    def add_lib(src, leaf=None):
        src = os.path.realpath(src)
        if src in copied:
            return copied[src]
        # The leaf name a dependent refers to is the file's install id leaf
        # when it has one (libepoxy.0.dylib), else its file name.
        if leaf is None:
            install_id, _, _ = load_commands(src)
            leaf = os.path.basename(install_id) if install_id else os.path.basename(src)
        if leaf in leaf_of and leaf_of[leaf] != src:
            raise SystemExit(f"bundle_stack: two different libraries named {leaf}: {leaf_of[leaf]} and {src}")
        leaf_of[leaf] = src
        dest = os.path.join(fw_dir, leaf)
        copied[src] = dest
        queue.append(src)
        return dest

    executables = []
    for rel, name in HELPERS:
        src = os.path.realpath(os.path.join(prefix, rel))
        executables.append((src, os.path.join(helpers_dir, name)))
    for src, name in extra_helpers:
        executables.append((src, os.path.join(helpers_dir, name)))
    for rel in DLOPENED:
        add_lib(os.path.join(prefix, rel))

    # Walk the dependency closure. Map each Mach-O to its rewrites.
    rewrites = {}  # dest -> list of (old, new)
    for src, dest in executables:
        copied[src] = dest
        queue.append(src)
    while queue:
        src = queue.pop()
        _, deps, rpaths = load_commands(src)
        exe_dir = os.path.dirname(src)
        changes = []
        for dep in deps:
            real = resolve(dep, src, rpaths, exe_dir)
            if real is None:
                continue
            dest = add_lib(real)
            changes.append((dep, "@rpath/" + os.path.basename(dest)))
        rewrites[copied[src]] = (src, changes, rpaths)

    exe_dests = {d for _, d in executables}
    for dest, (src, changes, rpaths) in sorted(rewrites.items()):
        shutil.copyfile(src, dest)
        os.chmod(dest, 0o755)
        args = []
        if dest not in exe_dests:
            args += ["-id", "@rpath/" + os.path.basename(dest)]
        for old, new in changes:
            if old != new:
                args += ["-change", old, new]
        for rp in rpaths:
            args += ["-delete_rpath", rp]
        args += ["-add_rpath", "@executable_path/../Frameworks" if dest in exe_dests else "@loader_path"]
        # Homebrew bottles and our build carry signatures; install_name_tool
        # invalidates them. sign-app.sh re-signs everything afterwards.
        run("install_name_tool", *args, dest)
        run("codesign", "--remove-signature", dest, check=False)

    # QEMU data.
    share = os.path.join(prefix, "share", "qemu")
    for name in QEMU_DATA:
        s = os.path.join(share, name)
        d = os.path.join(data_dir, name)
        if os.path.isdir(s):
            shutil.copytree(s, d, dirs_exist_ok=True)
        else:
            shutil.copyfile(s, d)

    repo = os.path.dirname(os.path.dirname(prefix))  # <repo>/build/prefix
    if "--no-metal-shader-converter" in argv:
        # CI nightlies/betas without the owner's installer (docs/ci-plan.md):
        # DXMT then compiles DXIL with airconv (SM 6.1).
        print("NOT bundling Apple's Metal Shader Converter (--no-metal-shader-converter): DXIL stays on airconv (SM 6.1)")
    else:
        msc = add_vendor_verbatim(METAL_SHADER_CONVERTER, fw_dir, pinned_sha256(repo, "metal-shader-converter"))
        print(f"bundled Apple's {os.path.basename(msc)} unmodified (pinned SHA-256)")

    print(f"bundled {len(exe_dests)} helpers, {len(copied) - len(exe_dests)} libraries into {contents}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
