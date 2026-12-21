#!/usr/bin/env python3
"""Writes the GitHub release notes for a nightly, beta or release build.

Used by nightly.yml, beta.yml and release.yml (docs/ci-plan.md). Everything
comes from the environment, so commit subjects never pass through a shell:

  NOTES_CHANNEL    nightly | beta | release
  NOTES_TITLE      the release title
  NOTES_VERSION    Seemless.version
  NOTES_LABEL      the file label (Seemless-<label>.dmg)
  NOTES_SHA        the commit
  NOTES_REF        the branch it was built from
  NOTES_RUN_URL    the workflow run
  NOTES_SIGN_KIND  adhoc | self-signed | apple-development | developer-id
  NOTES_PREVIOUS   the previous build of the same channel (tag), may be empty
  NOTES_COMMITS    `git log --oneline` since then, may be empty
  NOTES_METAL_SHADER_CONVERTER  false when the app was built without Apple's converter (nightly only)

Usage: release_notes.py <out.md>

No outside service is asked to summarise anything (docs/ci-plan.md "Release
notes": an LLM summary is an owner decision and off).
"""
import os
import sys

INTRO = {
    "nightly": (
        "> **Nightly build** of `main`, made automatically. It has not been tested by anyone: "
        "use a throwaway VM (`seemlessctl disk snapshot` first) and expect breakage."
    ),
    "beta": (
        "> **Beta**: a test build of work that is not in a release yet. It has had some testing, "
        "not the testing a release gets. Please report what you find."
    ),
    "release": "",
}

SIGNING = {
    "self-signed": (
        "Seemless is **self-signed and not notarized**. The first time, macOS says it cannot verify "
        "the app: click **Done**, then open **System Settings ▸ Privacy & Security** and click "
        "**Open Anyway** next to the Seemless message."
    ),
    "developer-id": "Seemless is signed with a Developer ID and notarized.",
    "apple-development": (
        "⚠️ This build is signed with an Apple Development certificate: it runs only on the "
        "developer's own Macs."
    ),
    "adhoc": (
        "⚠️ This build is **ad-hoc signed** (no signing certificate was set up in CI). macOS will "
        "refuse to open it on most Macs; it is here for testing the pipeline."
    ),
}


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    env = os.environ.get
    channel = env("NOTES_CHANNEL", "")
    if channel not in INTRO:
        print(f"release_notes: unknown channel {channel!r}", file=sys.stderr)
        return 2
    label = env("NOTES_LABEL", "")
    sha = env("NOTES_SHA", "")
    previous = env("NOTES_PREVIOUS", "")
    commits = env("NOTES_COMMITS", "").strip()
    sign_kind = env("NOTES_SIGN_KIND", "adhoc") or "adhoc"

    out = [f"## {env('NOTES_TITLE', '')}", ""]
    if INTRO[channel]:
        out += [INTRO[channel], ""]
    if env("NOTES_METAL_SHADER_CONVERTER", "true") == "false":
        out += [
            "> ⚠️ Built **without Apple's Metal Shader Converter**: Direct3D 12 shaders (DXIL) compile "
            "with airconv at Shader Model 6.1 instead of 6.6, so some D3D12 games that run in betas "
            "and releases will not run here.",
            "",
        ]
    out += [
        f"Built from `{env('NOTES_REF', '')}` at `{sha}` by [this workflow run]({env('NOTES_RUN_URL', '')}).",
        "",
        "### Requirements",
        "",
        "- A Mac with Apple silicon, macOS 26 or later.",
        "- Your own Windows 11 ARM ISO. Seemless never ships Windows or Microsoft tools.",
        "- On first run Seemless downloads the signed guest drivers (UTM's viogpu3d, Fedora's virtio-win).",
        "",
        "### Installing",
        "",
        f"Open `Seemless-{label}.dmg` and drag Seemless to Applications. {SIGNING.get(sign_kind, SIGNING['adhoc'])}",
        "",
        "### Files",
        "",
        "| File | What |",
        "|---|---|",
        f"| `Seemless-{label}.dmg` | The app, in a disk image |",
        f"| `Seemless-{label}.zip` | The same app, zipped |",
        "| `SHA256SUMS.txt` | SHA-256 of every file here |",
        "| `seemless-build-*.tar.gz`, other `*.tar.gz`, `SOURCES.txt` | Source offer: the complete source of "
        "every component in the app at its pinned revision, plus Seemless's patches and build scripts "
        "(GPL/LGPL compliance; see the app's Licenses folder) |",
        "",
    ]
    if commits:
        since = f"since `{previous}`" if previous else "in this build"
        lines = commits.splitlines()
        shown = lines[:300]
        out += [
            f"### Changes {since}",
            "",
            "<details><summary>" + f"{len(lines)} commit{'s' if len(lines) != 1 else ''}" + "</summary>",
            "",
            "```text",
            *shown,
            *([f"… and {len(lines) - len(shown)} more"] if len(lines) > len(shown) else []),
            "```",
            "",
            "</details>",
            "",
        ]
    with open(sys.argv[1], "w", encoding="utf-8") as f:
        f.write("\n".join(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
