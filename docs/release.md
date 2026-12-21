# Release packaging (WP8.1, WP8.2, WP8.5)

How a self-contained, signed `Seemless.app` is built, and what the owner sets
up once. Publishing (GitHub release, tags, uploads) is the owner's job; no
script here uploads anything.

## Commands

```bash
scripts/build-deps.sh all          # host stack in build/prefix (once)
scripts/package-release.sh         # → build/release/
scripts/release/source-archive.sh  # → build/release/Seemless-<version>-sources/
```

`scripts/package-release.sh` writes:

| File | What |
|------|------|
| `build/release/Seemless.app` | The release app (self-contained, signed) |
| `build/release/Seemless-<version>.dmg` | Signed dmg (app + Applications link); notarized and stapled when a notary profile is set |
| `build/release/Seemless-<version>.zip` | `ditto` zip of the (stapled) app |
| `build/release/SHA256SUMS` | Checksums of the dmg and zip |
| `build/release/audit.txt` | The otool audit (below) |
| `build/release/notarize.txt` | notarytool output, when notarized |

Options: `--skip-notarize`, `--allow-newer-minos` (local testing only:
turns a too-new minimum macOS into a warning and marks the build NOT
RELEASABLE), `--label <name>` (files named `Seemless-<name>.dmg/.zip`
instead of `Seemless-<version>`) and `--bundle-version <n>`
(`CFBundleVersion`, 1–3 dot-separated integers; default `Seemless.version`), and `--no-metal-shader-converter` (CI nightlies and betas without Apple's installer only: the converter and its notice row are left out, DXIL stays on airconv; never for a release).

CI builds the same way: nightly, beta and release workflows run this script
on GitHub's `xcode-27` runner and publish GitHub releases
(`docs/ci-plan.md` "What is built", with the secrets and variables the
owner sets up). Publishing by hand is unchanged.

## Bundle layout (WP8.1)

```
Seemless.app/Contents/
├── MacOS/Seemless
├── Helpers/        qemu-system-aarch64  qemu-img  swtpm  virgl_render_server  seemlessctl
│                   seemless-finewine-runner (FineWine runner, WP6.9; `--helper` in bundle_stack.py)
├── Frameworks/     every non-system dylib, all built from pinned source (build-deps.sh),
│                   plus Apple's libmetalirconverter.dylib as Apple ships it (below)
└── Resources/
    ├── qemu/       edk2-aarch64-code.fd, efi-virtio.rom, keymaps/, firmware/
    ├── image/      answer files, WinPE and guest scripts, recipes (no inventory)
    ├── guest-tools/ agent/ (seemless-agent-svc.exe, seemless-agent.exe, seemless-tools-setup.exe,
    │               install.cmd, version.txt), install.cmd, seemless-tools.iso (no drivers)
    └── Licenses/   THIRD-PARTY-NOTICES.md, Seemless-LICENSE.txt, each licence file
```

- `scripts/release/bundle_stack.py` copies the helpers, walks their
  dependency closure with `otool`, adds the libraries that are only
  `dlopen`ed (ANGLE's libEGL/libGLESv2, libdxmt-native, vkd3d-proton,
  MoltenVK), and rewrites every install name to
  `@rpath/<leaf>`. Executables get `LC_RPATH @executable_path/../Frameworks`,
  dylibs `@loader_path`. Rpaths into the build tree are deleted. A library that resolves into
  Homebrew stops the build: the app ships only libraries built from pinned
  source by `scripts/build-deps.sh` (P1, owner 2026-11-24).
- Leaf-name `dlopen()` searches the caller's and the main executable's
  `LC_RPATH` (`man dlopen`), so no `DYLD_*` variable is needed. Binaries with
  entitlements ignore `DYLD_*` anyway.
- `HostStack` (`kit/Sources/SeemlessKit/QEMUCommand.swift`) has two layouts.
  `locate(explicit:)` takes an explicit prefix first (`seemlessctl --prefix`,
  the app's Settings ▸ Developer ▸ Host stack folder or `--prefix` launch
  argument; no environment variable, docs/01 D17), then the app bundle containing the
  running executable (the app in `Contents/MacOS` or `seemlessctl` in
  `Contents/Helpers`), then `build/prefix` (development). In the bundle
  layout QEMU gets `-L Contents/Resources/qemu` and
  `RENDER_SERVER_EXEC_PATH` (virglrenderer has the `build/prefix` path
  compiled in). `ImageAssets.locate()` prefers `Contents/Resources/image`
  the same way.
- **Apple's Metal Shader Converter** (`libmetalirconverter.dylib` 4.0.4,
  docs/10 Q14, owner "Bundle it"):
  - **What it is:** DXMT's DXIL front end. DXMT finds it next to
    `libdxmt-native.dylib`.
  - **Not built from source:** the owner installs Apple's package from
    https://developer.apple.com/metal/shader-converter/, which puts it in
    `/usr/local/lib`.
  - **Copied verbatim:** `bundle_stack.py` copies it unmodified (no
    relinking, thinning or `lipo`, and no re-signing; `sign-app.sh` skips
    it) after checking it against the SHA-256 pinned in `versions.lock`.
  - **Audit exception:** the audit exempts this one file from the
    arm64-only and rpath rules, but only when it matches that hash and
    still carries Apple's signature. Apple's rpaths in it are inert: it
    loads only system libraries.
  - **Cost:** it is universal (x86_64 + arm64), **60 MB** of the bundle,
    about half of it the unused x86_64 slice. Thinning it is an open owner
    question (below).
- `scripts/release/audit-bundle.sh` checks every Mach-O in the bundle and
  fails the build on: an architecture other than arm64; a load command that
  is not `/usr/lib`, `/System/Library` or `@rpath`/`@loader_path`/
  `@executable_path` resolving inside the bundle; an absolute rpath; a
  dylib id that is not `@rpath/<leaf>`; anything naming `build/prefix`, a
  home directory or Homebrew; a minimum macOS newer than
  `LSMinimumSystemVersion`. It also fails on any Windows driver file
  (`.inf`, `.sys`, `.cat`) or a `Resources/guest-drivers` folder, and when
  `Resources/guest-tools` lacks the agent, `seemless-tools-setup.exe`,
  `install.cmd` or `seemless-tools.iso`, the ISO carries drivers, or the
  agent is an `--msvc` build.
- **Guest tools** (owner, 2026-12-15): `package-release.sh` builds them with
  `guest/tools/build.sh --out build/release/guest-tools` (needs the
  `aarch64-pc-windows-gnullvm` target and LLVM-MinGW: `scripts/bootstrap.sh
  --fetch-llvm-mingw`), so every new VM gets the agent and VMs without one
  get a tools CD built with the downloaded drivers (docs/06 "Installing
  tools without an agent"). `scripts/release/agent_licenses.py` writes the
  licences of the Rust crates, Rust std and the LLVM-MinGW runtime linked
  into the exes for the notices; `source-archive.sh` adds `cargo vendor` of
  the agent's crates (it may download from crates.io).

### Guest drivers: downloaded on the user's Mac, not bundled (Q13)

The app contains no Windows guest drivers (owner decision Q13,
2026-12-14, docs/10; NetKVM and vioserial the same way, owner 2026-12-14).
On first run the welcome flow downloads, one after the other, every
release in `GuestDriverRelease.all`:

| Release | File | Kept |
|---------|------|------|
| `neptune-drivers` (UTM v0.6) | `viogpu3d-arm64x-signed.zip`, 2.8 MB, SHA-256 `723131a1…` | `viogpu3d` |
| `virtio-win` (Fedora 0.1.302-1) | `virtio-win-0.1.302-1.noarch.rpm`, 283 MB, SHA-256 `2f58eea0…` | `netkvm`, `vioserial` (w11/ARM64, no `.pdb`), `virtio-win_license.txt` |

The RPM's files are hard links whose data sits on the last link, so the
installer unpacks its whole `drivers/` tree (about 840 MB, 10 s) into the
scratch folder with `/usr/bin/tar` and then keeps only the two folders;
11 MB stay. Fedora publishes only MD5s; the SHA-256 was taken from the
download (MD5 matched) on 2026-12-14.

The Neptune release is pinned in kit (`GuestDriverRelease.pinned`) and in
`scripts/versions.lock` (`neptune-drivers`: v0.6,
`viogpu3d-arm64x-signed.zip`, 2,784,710 bytes, SHA-256 `723131a1…`; a kit
test checks the two agree). `GuestDriverInstaller` resumes a partial
download (HTTP Range, `<root>/cache/guest-drivers/<sha>.zip.part`), checks
size and SHA-256 before using the file, unpacks it with `ditto` and moves
`drivers/viogpu3d` to `<root>/guest-drivers/viogpu3d` with a `.release`
record (virtio-win: `.release-virtio-win`; one record per release, so either
can be bumped alone). `GuestDrivers.locate()` looks there after an explicit folder
(`seemlessctl drivers status --guest-drivers`, the app's Developer setting or
`--guest-drivers` launch argument)
and the bundle's `Resources/guest-drivers` (kept empty in releases) and
before a developer's `build/guest-drivers`; a downloaded folder holding
only NetKVM and vioserial (the graphics download failed) is still used when
nothing else is found. Every new VM waits for them (owner, 2026-12-15):
the welcome flow and the New VM sheet start the download and keep Install
Windows / Create disabled until it is done; offline they say so and offer
Try Again; `createAutomatic` waits for a running download and refuses to
build without the drivers (an alert, or Try Again in the welcome flow).
`seemlessctl image build` downloads missing drivers first
(`GuestDriverSetup.ensure`) and stops with "Try again once this Mac is
online" if it cannot; `--no-drivers` builds without them on purpose.

- `seemlessctl drivers [status]` prints each pin, its install and the folder
  installs would use; `seemlessctl drivers fetch [--root <dir>] [--release
  <name>]` downloads them (`--url` with one `--release` fetches the same
  file from elsewhere; the hash still decides).
- The app's Settings ▸ Developer ▸ Driver download URL and virtio-win
  download URL (or the `--drivers-url` / `--virtio-drivers-url` launch
  arguments) do the same for tests (a local server serving the cached
  files), so a first run can be checked without GitHub or Fedora.
- Bumping a driver: change the Swift pin and its versions.lock line
  together, after checking the new release's signatures (docs/01 D12; for
  virtio-win, that the w11/ARM64 catalogs are Microsoft-signed).

## Signing and notarization (WP8.2)

**Preview 1 is signed with a self-signed certificate and is not notarized**
(owner, 2026-11-24: "We will use a self-sign cert for now"). Developer ID
signing and notarization stay in the scripts for later.

`scripts/release/sign-app.sh` signs inside-out with the hardened runtime:
each dylib in `Frameworks/`, each helper, then the bundle. It works out the
kind of signature from the identity given with `--sign-identity` (or `SEEMLESS_SIGN_IDENTITY`, which CI uses; the flag wins):

| Kind | Identity | Team ID | Library validation | Notarized | Who can open it |
|------|----------|---------|--------------------|-----------|-----------------|
| ad-hoc | none | none | off (`disable-library-validation`) | no | The Mac that built it |
| **self-signed** (Preview 1) | from `make-signing-cert.sh` | none | off (`disable-library-validation`) | no (Apple notarizes only Developer ID code) | Anyone, after allowing it once (below) |
| Developer ID | "Developer ID Application: …" | yes | on | yes, with `--notary-profile` (or `SEEMLESS_NOTARY_PROFILE`) | Anyone, no warning |

| Binary | Entitlements |
|--------|--------------|
| `Helpers/qemu-system-aarch64` | `app/Entitlements/qemu.entitlements`: `com.apple.security.hypervisor` |
| Everything else | `app/Entitlements/app.entitlements`: none |

- **The hypervisor entitlement works with every kind.** It is not a
  restricted entitlement. Checked 2026-11-24: an app signed with a
  self-signed test identity booted the firmware VM from a copied location.
- **`disable-library-validation` is still needed for self-signed builds.**
  A self-signed certificate has no Apple Team ID, so with library validation
  on, QEMU refuses its own bundled dylibs ("mapping process and mapped file
  (non-platform) have different Team IDs"; checked by re-signing QEMU
  without it). `sign-app.sh` adds it to temporary copies of the entitlements
  for ad-hoc and self-signed builds only. Developer ID builds use the files
  unchanged.
- **No JIT entitlement.** Seemless only runs `-accel hvf`, so TCG never
  maps its JIT buffer. Checked: firmware boots under the hardened runtime
  without `com.apple.security.cs.allow-jit`.
- Self-signed and ad-hoc builds are not timestamped; Developer ID builds are.
- `package-release.sh` notarizes only Developer ID builds with
  a notary profile (`--notary-profile`) set. For a self-signed build it says why it
  skipped notarization and carries on.
- `com.apple.vm.networking` (vmnet) is not requested: the default network is
  user-mode (slirp). R11.

### Owner's one-time setup (self-signed, Preview 1)

Nothing secret goes into the repository, the scripts or the environment
files. The scripts only take **names**.

1. Create the identity in your login keychain (run it yourself, once):
   ```bash
   scripts/release/make-signing-cert.sh
   ```
   It makes "Seemless Self-Signed" (a 10-year RSA code-signing certificate),
   imports it so that only `codesign` may use the key, and asks macOS to
   trust it for code signing (macOS asks for your password; you can skip
   that step). The first signing may show a keychain prompt for
   `codesign`: choose **Always Allow**.
2. For each release:
   ```bash
   scripts/package-release.sh --sign-identity "Seemless Self-Signed"
   ```
   then `scripts/release/source-archive.sh`, and upload the dmg/zip,
   `SHA256SUMS` and the `Seemless-<version>-sources/` folder to the GitHub
   release.
3. For CI later (`docs/ci-plan.md`), export the identity as a `.p12`.
   macOS asks for an export password, which becomes a CI secret:
   ```bash
   security export -k login.keychain-db -t identities -f pkcs12 -o ~/Desktop/seemless-signing.p12
   ```
   This exports every identity in the keychain. To export only Seemless's,
   use Keychain Access ▸ My Certificates ▸ "Seemless Self-Signed" ▸
   right-click ▸ Export. Keep the `.p12` out of the repository.

Later, with a Developer ID: create the certificate in Xcode ▸ Settings ▸
Accounts, store notary credentials once with
`xcrun notarytool store-credentials seemless-notary --apple-id <Apple ID> --team-id <TEAMID>`
(it prompts for the secret itself), then package with
`--sign-identity "Developer ID Application: <Name> (<TEAMID>)" --notary-profile seemless-notary` (the variables `SEEMLESS_SIGN_IDENTITY` / `SEEMLESS_NOTARY_PROFILE` still work, e.g. in CI).

### First launch for testers (self-signed builds)

Gatekeeper blocks an app that is not notarized (`spctl` says "rejected" for
the self-signed build). Each tester allows it once:

1. Open the dmg and drag Seemless to Applications.
2. Open Seemless. macOS says it cannot verify the app; click **Done** (not
   Move to Trash).
3. Open **System Settings ▸ Privacy & Security**, scroll to Security, and
   click **Open Anyway** next to the Seemless message. Confirm with your
   password or Touch ID, then **Open**.

From then on it opens normally, until the next version replaces it.
Control-click ▸ Open no longer skips this check on macOS 15 and later, so
it does not help on macOS 26. Alternative for people comfortable with
Terminal: `xattr -dr com.apple.quarantine /Applications/Seemless.app`.

## Licence compliance (WP8.5)

Seemless's own code is MIT (repo `LICENSE`; owner, 2026-11-24, docs/10 Q10),
shipped as `Resources/Licenses/Seemless-LICENSE.txt` and named first in the
notices. Each upstream keeps its own licence. No Windows ISOs, images or keys
are distributed in any form.

- `THIRD_PARTY.md` → "Shipped in Seemless.app" is the source of truth for
  components we build. `scripts/release/gen_notices.py` turns it into
  `Resources/Licenses/THIRD-PARTY-NOTICES.md` (component tables, the source
  offer and replacement note, every licence text) and copies each licence
  file. A listed file that is missing fails the build.
- `scripts/release/source-archive.sh` writes the source offer: a
  `git archive` of each pinned SHA (checked against `versions.lock`), each
  submodule the build uses at its recorded commit (QEMU's `roms/edk2` and
  `roms/ipxe`, because we ship their firmware binaries), QEMU's downloaded
  meson subprojects, and `seemless-build-<version>.tar.gz` (`patches/`,
  `build-deps.sh`, `versions.lock`, `scripts/release/`, `THIRD_PARTY.md`).
  `SOURCES.txt` lists every file with its sha256 and origin.

## Open items (owner decisions)

These are recorded in docs/10 ("Release packaging findings"). The scripts
flag them but do not decide them. L1–L3 (Homebrew libraries needing macOS
27, unpinned versions, LGPL-3 parts) are resolved: the libraries are built
from pinned source for macOS 26 and QEMU drops gnutls, SDL, libusb and zstd
(docs/02 "Building the host stack").

1. **libtpms TPM 2.0 code** is under the TCG's BSD-style licence, which
   says it grants no patent licence. Redistribution with notice is allowed.
2. **virglrenderer Neptune files**: per-file headers not yet read (the
   repository licence is MIT).
3. **UTM's logo in the firmware** (docs/10 rule 6): `edk2-aarch64-code.fd`
   is still QEMU/UTM's build.
4. **Guest drivers** (Q13, decided 2026-12-14): never bundled; the app
   downloads UTM's signed release on the user's Mac (above). NetKVM and
   vioserial are downloaded from Fedora's virtio-win the same way (owner,
   2026-12-14). Guest tools (the agent): bundled since 2026-12-15 (Q12
   settled: LLVM-MinGW build, no Microsoft CRT).
5. QEMU logs `rom: file vgabios-ramfb.bin … No such file` at start: the
   ramfb device looks for SeaBIOS's legacy VGA ROM, which UEFI on aarch64
   does not use. Not bundled on purpose (SeaBIOS is LGPL-3.0); harmless.
6. **Thinning Apple's converter** (docs/10 Q15, open): dropping its x86_64
   slice would save about 30 MB, but it changes Apple's binary and its
   signature, a licence question the owner has not cleared. Until then it
   ships unmodified.