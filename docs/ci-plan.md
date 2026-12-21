# CI and release channels

**Status (2026-12-21):** nightly, beta and release are written
(`.github/workflows/nightly.yml`, `beta.yml`, `release.yml`, sharing
`build-release.yml`); see "What is built" below. None has run on GitHub
yet. `pr.yml`, `validate-issue-version.yml`, the LLM notes, the Sparkle
feed and the wiki are not done.

Owner request (2026-11-24): once Preview 1 is ready for testing, replace
the single `ci.yml` with **PR builds, nightly builds, beta builds and
release builds**. The feature set should be similar to the Endfield FineWine
project's workflows (`~/Github/FineWine/.github/`; the doc's first draft called it `~/Github/Endfield_FineWine`). One difference:
**nothing is announced outside GitHub.** No Discord, Bluesky, webhooks or
other outside notifications. The only signs of a new build are GitHub
Releases, tags, job summaries, and the app's own update check against
GitHub.

Roadmap item: Preview 1 P8 (`docs/09-roadmap.md`). The current CI is
`.github/workflows/ci.yml` (it runs `scripts/check.sh` on the `xcode-27`
image with Xcode 27.2).

## Channels

| Workflow | Trigger | What it publishes | Modelled on |
|----------|---------|-------------------|-------------|
| `pr.yml` | Pull requests to `main`, with path filters | Nothing. It runs `scripts/check.sh` (Swift, Rust, proto `--check`), a build of the app and release bundle, and `audit-bundle.sh`; it uploads the app as a workflow artifact for reviewers, and writes a job summary | FineWine `build.yml` |
| `nightly.yml` | `schedule` (daily, UTC) + `workflow_dispatch` | A new GitHub **pre-release** per run, tagged `nightly_<version>.<YYYYMMDD>_<sha>`. A change gate skips the run when nothing it is built from changed since the newest `nightly_*` tag, and a failed build is retried the next night. Nothing is replaced or deleted | FineWine `nightly.yml` |
| `beta.yml` | Push to `beta/**` branches, or a manual run on one | A pre-release tagged `beta_<YYYYMMDD>.<n>`, numbered across all betas, with `--latest=false`. A commit that already has a beta isn't published twice. Its own concurrency group | FineWine `beta.yml` |
| `release.yml` | Push to `release/<version>` branches, or `workflow_dispatch` with a version | The full release: tag `<version>`, title "Seemless <version>", marked latest. It refuses a version that is already published (immutable releases on). Assets go up while the release is a draft. It checks that the app's `CFBundleShortVersionString` matches. It opens a PR that refreshes the issue-template version dropdowns | FineWine `release.yml` |
| `validate-issue-version.yml` | Issues opened or edited | Requires bug reports to name a full release version | FineWine, same name |

Shared pieces, as reusable workflows (`workflow_call`):
- **`build-stack.yml`:** `scripts/build-deps.sh all` into `build/prefix`,
  cached by a key from `scripts/versions.lock`, `patches/**` and the build
  scripts. The stack takes hours to build, so the cache is what makes
  nightlies cheap.
- **`build-app.yml`:** the agent, the app, `scripts/package-release.sh`,
  signing, notarization, the dmg and zip, `SHA256SUMS.txt`, and the GPL
  source archive (`scripts/release/source-archive.sh`). The source archive
  is attached to every published build, nightly and beta too, because
  copyleft source must go with each binary we ship.

## Release contents

Every published build carries: `Seemless-<version>.dmg`, `Seemless-<version>.zip`,
`SHA256SUMS.txt`, the source-offer archive and the release notes. It never
carries Windows media or Microsoft tools (CLAUDE.md).

## Release notes

They are generated from the commits since the previous tag of the same
channel, with the raw commit list as a collapsible fallback. FineWine
summarises with an LLM through OpenRouter. That sends commit text to an
outside service, so it's **off by default** here. It's an owner decision,
and needs a secret the owner adds.

## Updates in the app (ties to WP8.3)

The app's updater (WP8.3, Sparkle) offers channels **Release**, **Beta**
and **Nightly**. The feeds come only from GitHub: an appcast attached to
each release, or GitHub Pages in this repository. Sparkle's EdDSA signing
key is the owner's (a GitHub secret).

## Wiki (optional)

FineWine generates its wiki from the docs with `git-wiki-builder` and an AI
model. The wiki stays on GitHub, so it is allowed, but it needs the owner's
model secret. It is optional and off by default.

## Secrets and gates (all the owner's)

- **Signing certificate** (`.p12` and its export password) as GitHub
  secrets. Preview 1 uses the **self-signed** identity from
  `scripts/release/make-signing-cert.sh` (owner, 2026-11-24), exported as
  in `docs/release.md`. The job imports it into a temporary keychain and
  passes its name in `SEEMLESS_SIGN_IDENTITY`. Self-signed builds are not
  notarized: testers allow the app once in System Settings ▸ Privacy &
  Security, and the release notes say so. Without the secret, builds are
  ad-hoc signed and labelled so.
- **Later: Developer ID certificate and a notary API key**, which replace
  the self-signed identity and enable notarization
  (`SEEMLESS_NOTARY_PROFILE`).
- **Sparkle EdDSA private key** (WP8.3).
- **Windows agent in CI:** published agents build with LLVM-MinGW
  (docs/10 Q12, decided 2026-12-14), so no Microsoft CRT/SDK or licence
  step is involved. CI today runs `cargo check` for
  `aarch64-pc-windows-gnullvm` (no linker needed); a release job that links
  the agent runs `scripts/bootstrap.sh --fetch-llvm-mingw` (pinned,
  SHA-256 checked) and `guest/tools/build-agent.sh`.
- **Runner:** GitHub's Apple silicon `xcode-27` image (macOS 27, Xcode
  27.0–27.2; `DEVELOPER_DIR` picks 27.2), the Xcode line the project is
  developed with. `macos-26` works as a label but only has Xcode 26.x
  (Swift 6.3). Both images install rustup with Homebrew (keg-only, no
  `~/.cargo/bin`), which `scripts/lib/rust-env.sh` handles.
- **Repository settings:** immutable releases, and tag protection for
  `nightly_*`, `beta_*` and version tags.

## What is built (2026-12-21)

The three channels above, differing from the plan where noted:

| Workflow | Tag | Title | Files |
|----------|-----|-------|-------|
| `nightly.yml` (04:00 UTC, or Run workflow) | `nightly_<version>.<YYYYMMDD>_<12-char sha>` | Seemless `<version>` Nightly `<YYYY-MM-DD>` (`<sha7>`) | `Seemless-<version>-nightly.<YYYYMMDD>.<sha7>.dmg/.zip` |
| `beta.yml` (push to `beta/**`, or Run workflow on one) | `beta_<YYYYMMDD>.<n>` | Seemless `<version>` Beta `<n>` | `Seemless-<version>-beta.<n>.dmg/.zip` |
| `release.yml` (push to `release/<x.y.z>`, or Run workflow with a version) | `<x.y.z>` | Seemless `<x.y.z>` | `Seemless-<x.y.z>.dmg/.zip` |

- **Every release** also carries the whole source offer
  (`scripts/release/source-archive.sh`: each `*.tar.gz` and `SOURCES.txt`)
  and `SHA256SUMS.txt` over all assets (`.github/scripts/collect_assets.sh`).
  Notes come from `.github/scripts/release_notes.py`: requirements, how to
  open a self-signed app, the files, and the commits since the previous
  build of the same channel. No outside service is asked.
- **Nightly gate:** compared with the newest `nightly_*` tag (by tag date).
  Changes only under `docs/`, `.github/ISSUE_TEMPLATE/`, `*.md` or `LICENSE`
  build nothing. A manual run always builds. It is not also compared with
  the newest release (FineWine does that); add it if nightlies after a
  release feel redundant.
- **Nightly/beta are `--prerelease --latest=false`**; a release is
  `--latest`. A tag that already exists is kept (re-runs publish nothing
  new). A release refuses a version that is published, or a tag at another
  commit, before building, and refuses to publish an ad-hoc signed build.
- **Release version:** `release/<x.y.z>` must equal `Seemless.version`
  (`kit/Sources/SeemlessKit/Seemless.swift`): bump it on the branch first.
  After packaging, `CFBundleShortVersionString` is checked against it.
- **CFBundleVersion** is the UTC build time `YYYYMMDD.HHMM` in every
  channel (`build-app.sh` / `package-release.sh --bundle-version`), one
  counter that only goes up, which is what Sparkle compares (WP8.3).
  `CFBundleShortVersionString` stays `Seemless.version`. Local builds keep
  `Seemless.version` for both.
- **Build (`build-release.yml`):** on `xcode-27` with Xcode 27.2, like
  `ci.yml`. It frees disk (other Xcodes, Android SDK), installs Homebrew's
  build tools (meson, ninja, cmake, pkg-config, autotools, bison, zstd,
  llvm@15, llvm, glslang and mingw-w64 for vkd3d-proton's widl), the Metal Toolchain, Apple's Metal Shader Converter, the
  pinned Rust toolchain + gnullvm target and LLVM-MinGW
  (`bootstrap.sh --fetch-llvm-mingw`, cached), then
  `build-deps.sh fetch && all` on a cache miss, `package-release.sh
  --label … --bundle-version …`, a signature and version check, and the
  source offer. It uploads `seemless-<channel>` (7 days) and, on failure,
  `build/logs` as `build-logs-<channel>`.
- **Host stack cache:** `build/prefix` + `build/stamps`, key
  `stack-v1-xcode27.2-<hash of versions.lock, build-deps.sh, scripts/lib,
  patches>`. The stack step stops at 300 min; a run that fails or times out
  saves the finished components as `…-partial-<run>` and the next run with
  the same inputs restores that and goes on (a stamp means "done for these
  inputs"). Caches made on `main` are visible to `beta/*` and `release/*`;
  the cache limit (10 GB per repository by default) is untested against the
  stack's real size, and so is whether a cold stack build fits the runner's
  disk and 6 h.
- **Actions** are used by commit SHA, pinned in `scripts/versions.lock`;
  `scripts/check.sh` fails on a workflow action not pinned there.

### Owner setup before the first run

| Where | Name | What |
|-------|------|------|
| Secret | `MACOS_SIGNING_CERTIFICATE` | base64 of the `.p12` from docs/release.md step 3 (`base64 -i seemless-signing.p12 \| pbcopy`) |
| Secret | `MACOS_SIGNING_CERTIFICATE_PASSWORD` | its export password |
| Variable | `MACOS_SIGNING_IDENTITY` | optional; default `Seemless Self-Signed` |
| Variable | `METAL_SHADER_CONVERTER_PKG_URL` | a URL CI can download Apple's Metal Shader Converter installer from (Apple's own link needs an Apple ID). The installed dylib must match the SHA-256 pinned in `versions.lock` (4.0.4), or the build stops. Required for a release (the app bundles it, docs/10 Q14). A nightly or beta without it is built with `package-release.sh --no-metal-shader-converter`: no converter in the app, DXIL on airconv (SM 6.1), a warning in the job and the notes, its own stack cache (`-msc-false-`) |
| Settings | Immutable releases; tag protection for `nightly_*`, `beta_*`, `[0-9]*` | as above |

Without the certificate, nightlies and betas are ad-hoc signed and their
notes say so; a release stops instead.

### Not done

- `pr.yml` (PR builds with path filters) and `validate-issue-version.yml`
  (there are no issue forms yet), and release.yml's PR that refreshes
  issue-form version lists.
- Notarization in CI (Developer ID and a notary key are later).
- The Sparkle appcast (WP8.3) and the optional LLM notes and wiki.

### First beta run (2026-12-21)

`beta/1.0.0` at `f36f711` failed in "Apple's Metal Shader Converter": no
`METAL_SHADER_CONVERTER_PKG_URL` was set (no variables or secrets at all),
and Apple's download needs an Apple ID, so CI cannot fetch it itself.
Owner (2026-12-21): optional for nightlies, required for betas and
releases; the next beta run (50864355718) then failed on purpose. Owner,
same day: optional for betas too, so only a release needs the variable. Everything before that step (disk, Homebrew, Metal Toolchain)
passed on the `xcode-27` runner.

Third beta run (50867495680, 2026-12-21): the converter was skipped as
intended, the stack build went through the libraries, ANGLE, epoxy, DXMT,
virglrenderer and libtpms, then swtpm's configure stopped: "gawk is
required" (the runner has only BSD awk). With `gawk` installed, the next
run (50877230136) resumed at swtpm from the partial cache and stopped on
"socat is required". Both are only checked when swtpm's tests are enabled,
and build-deps.sh never runs them, so swtpm is now configured with
`--disable-tests` (no gawk, socat or expect needed). That changes
build-deps.sh and so the stack cache key: the next run builds the stack
from the start (about 14 min up to swtpm). `glslang` is installed as a
precaution for Mesa's Vulkan build (not confirmed needed).

Fifth beta run (50879813316): the whole stack built through swtpm, QEMU and
MoltenVK (26 min from scratch, 19:33–19:59 UTC), then vkd3d-proton's meson setup
stopped: `x86_64-w64-mingw32-widl` not found (its `build-widl.txt` names
it; Homebrew's `mingw-w64` has it). The linker errors in that log are only
meson's probes. `mingw-w64` is now installed. vkd3d-proton's meson.build at
the pin needs only widl and glslang; Mesa's needs bison and flex (Xcode
has flex) and Homebrew llvm 23.x (the runner had 23.1.7). That run saved a
partial cache, so the next one resumes at vkd3d.

Sixth beta run (50886810744): resumed at vkd3d, built vkd3d-proton and
KosmicKrisp (stack complete, saved under the full key), then
`package-release.sh` passed (ad-hoc signed: no certificate secret). The
source offer failed: the workflow passes a relative `--out`, and
`source-archive.sh` cd's into `build/src/qemu` before writing QEMU's
subprojects tarball. The script now makes `--out` absolute, and finds
cargo through `scripts/lib/rust-env.sh` instead of assuming
`~/.cargo/bin/cargo` (absent on GitHub's runners), which would have been
the next failure (`cargo vendor` of the agent's crates).

Seventh beta run (50892651000): the first full cache hit (stack restored,
no build), then packaging failed in `gen_notices.py`: "licence file
missing: build/src/qemu/COPYING". The notices copy licence files from
`build/src`, which the cache does not hold (it passed in the run before
only because that run had just built the stack). `build-release.yml` now
fetches the pinned sources (and QEMU's meson subprojects) in a "Pinned
sources" step before packaging, not only before the source offer.

Eighth beta run (50896761365, `f86875a`): **passed**. Stack from the cache,
packaging, source offer and publish all ran; it published the pre-release
`beta_20261221.1` "Seemless 0.0.1 Beta 1" (not latest, no latest release
exists yet): `Seemless-0.0.1-beta.1.dmg` (54 MiB), `.zip` (46 MiB),
`SHA256SUMS.txt`, `SOURCES.txt` and the source offer as 70 separate
`*.tar.gz` assets (largest Mesa, 128 MiB), so the release page lists ~75
files. Ad-hoc signed and without the converter, as its notes say. The app
itself was not opened or tested.

