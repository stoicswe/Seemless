# Third-party components

Every dependency gets a row when it is added (CLAUDE.md, docs/10). Licences
below were read from each repository's GitHub metadata on the date shown;
`NOASSERTION` means GitHub could not identify a single licence and the files
must be read by hand before the component ships.

## Shipped in Seemless.app (WP8.5)

`scripts/release/gen_notices.py` reads this table to write
`Contents/Resources/Licenses/THIRD-PARTY-NOTICES.md` and to copy each
licence file into the app; a missing file fails the release build. Paths are
relative to the repository (`build/src/<name>` is the checkout of the pin in
`scripts/versions.lock`). Nothing in the app comes from Homebrew: every
library is built from a pinned source by `scripts/build-deps.sh`, and
`bundle_stack.py` refuses a Homebrew library (owner, 2026-11-24).
`scripts/release/source-archive.sh` builds the source offer for every row.

| Component | Version / SHA | Licence | Source | Licence files | In the app as |
|-----------|---------------|---------|--------|---------------|---------------|
| QEMU (utmapp/qemu `utm-edition`) | `8ab298b` + `patches/qemu/` | GPL-2.0-only; some files LGPL-2.1 / BSD / MIT (`LICENSE`) | https://github.com/utmapp/qemu | build/src/qemu/COPYING, build/src/qemu/COPYING.LIB, build/src/qemu/LICENSE | `Helpers/qemu-system-aarch64`, `Helpers/qemu-img` (separate executables) |
| EDK II firmware (QEMU `pc-bios`, `roms/edk2` `4dfdca6`) | QEMU's prebuilt `edk2-aarch64-code.fd` | BSD-2-Clause-Patent plus the licences in `edk2-licenses.txt` | https://github.com/tianocore/edk2 | build/src/qemu/pc-bios/edk2-licenses.txt | `Resources/qemu/edk2-aarch64-code.fd` |
| iPXE (QEMU `pc-bios`, `roms/ipxe` `4bd064d`) | QEMU's prebuilt `efi-virtio.rom` | GPL-2.0-or-later (parts UBDL) | https://github.com/ipxe/ipxe | build/src/qemu/roms/ipxe/COPYING, build/src/qemu/roms/ipxe/COPYING.GPLv2, build/src/qemu/roms/ipxe/COPYING.UBDL | `Resources/qemu/efi-virtio.rom` (virtio-net option ROM) |
| utmapp/virglrenderer (`macos-next`) | `dd0652b` + `patches/virglrenderer/` | MIT (`COPYING`); Neptune files' own headers still to check | https://github.com/utmapp/virglrenderer | build/src/virglrenderer/COPYING | `Frameworks/libvirglrenderer.1.dylib`, `Helpers/virgl_render_server` |
| utmapp/libepoxy (`macos-venus`) | `15d904d` | MIT | https://github.com/utmapp/libepoxy | build/src/libepoxy/COPYING | `Frameworks/libepoxy.0.dylib` |
| ANGLE (utmapp/WebKit, `Source/ThirdParty/ANGLE`) | `6a7f464` | BSD-3-Clause | https://github.com/utmapp/WebKit | build/src/webkit-angle/Source/ThirdParty/ANGLE/LICENSE | `Frameworks/libEGL.dylib`, `Frameworks/libGLESv2.dylib` |
| utmapp/dxmt | `1fe2e75` | LGPL-2.1-or-later | https://github.com/utmapp/dxmt | build/src/dxmt/LICENSE, build/src/dxmt/COPYING.LIB | `Frameworks/libdxmt-native.dylib` (replaceable dylib) |
| osy/vkd3d-proton (`neptune`) | `a8b7cd4` + `patches/vkd3d-proton-npt/` | LGPL-2.1 | https://github.com/osy/vkd3d-proton | build/src/vkd3d-proton-npt/COPYING, build/src/vkd3d-proton-npt/LICENSE, build/src/vkd3d-proton-npt/AUTHORS | `Frameworks/libvkd3d-proton-d3d12.dylib`, `-d3d12core.dylib` (replaceable dylibs) |
| dxil-spirv | `7ecda13` | MIT | https://github.com/HansKristian-Work/dxil-spirv | build/src/vkd3d-proton-npt/subprojects/dxil-spirv/LICENSE.MIT | In d3d12core |
| dxbc-spirv | `d5b0643` | MIT | https://github.com/doitsujin/dxbc-spirv | build/src/vkd3d-proton-npt/subprojects/dxil-spirv/subprojects/dxbc-spirv/LICENSE | In d3d12core |
| SPIRV-Cross (dxil-spirv's) | `4b7bcb7` | Apache-2.0 | https://github.com/KhronosGroup/SPIRV-Cross | build/src/vkd3d-proton-npt/subprojects/dxil-spirv/third_party/SPIRV-Cross/LICENSE | In d3d12core |
| SPIRV-Tools (dxil-spirv's) | `199cb20` | Apache-2.0 | https://github.com/KhronosGroup/SPIRV-Tools | build/src/vkd3d-proton-npt/subprojects/dxil-spirv/third_party/SPIRV-Tools/LICENSE | In d3d12core |
| osy/directx-native | `7258be1` | Apache-2.0 | https://github.com/osy/directx-native | build/src/directx-native/LICENSE | In d3d12core and DXMT |
| KhronosGroup/MoltenVK | v1.4.2 `db66022` + `patches/moltenvk/` | Apache-2.0 | https://github.com/KhronosGroup/MoltenVK | build/src/moltenvk/LICENSE | `Frameworks/libMoltenVK.dylib` |
| 3Shain/dxmt (upstream) | `ca4f7fb` (merged into the utmapp/dxmt pin by `patches/dxmt-d3d12/`) | LGPL-2.1-or-later ("Copyright (c) 2023-2026 Feifan He for CodeWeavers", read 2026-12-13; the merged tree in build/src/dxmt carries the same licence texts) | https://github.com/3Shain/dxmt | build/src/dxmt/LICENSE, build/src/dxmt/COPYING.LIB | In `Frameworks/libdxmt-native.dylib` (D3c, WP7.10): D3D11, DXGI and D3D12 in one replaceable dylib, built by `scripts/build-deps.sh dxmt` with `patches/dxmt-d3d12/`. Owner approved the pin 2026-12-13 |
| Apple Metal Shader Converter | 4.0.4 (dylib SHA-256 `cfb74a34127b98f2…`, `versions.lock` `metal-shader-converter`) | Apple's licence, read and accepted by the owner; redistribution approved (docs/10 Q14); third-party notices in `Acknowledgements.rtf` | https://developer.apple.com/metal/shader-converter/ | /usr/local/include/metal_irconverter/LICENSE.txt, /usr/local/include/metal_irconverter/Acknowledgements.rtf | `Frameworks/libmetalirconverter.dylib`, Apple's universal binary, unmodified and Apple-signed (DXMT's DXIL front end; header at build time only) |
| SPIRV-Cross (MoltenVK's) | `6c09849` | Apache-2.0 | https://github.com/KhronosGroup/SPIRV-Cross | build/src/mvk-spirv-cross/LICENSE | In MoltenVK |
| SPIRV-Tools (MoltenVK's) | `0d6fd73` | Apache-2.0 | https://github.com/KhronosGroup/SPIRV-Tools | build/src/mvk-spirv-tools/LICENSE | In MoltenVK |
| SPIRV-Headers (MoltenVK's) | `29981f6` | MIT-style Khronos licence | https://github.com/KhronosGroup/SPIRV-Headers | build/src/mvk-spirv-headers/LICENSE | In MoltenVK |
| cereal | `a56bad8` | BSD-3-Clause | https://github.com/USCiLab/cereal | build/src/mvk-cereal/LICENSE | In MoltenVK |
| Mesa: KosmicKrisp Vulkan driver (`mesa-26.3.1`) | `fec8830` + `patches/mesa/` | MIT (the files built into the driver; Mesa's other licences are in `licenses/` and `docs/license.rst`) | https://gitlab.freedesktop.org/mesa/mesa | build/src/mesa/docs/license.rst, build/src/mesa/licenses/MIT | `Frameworks/libvulkan_kosmickrisp.dylib` (Venus' default Vulkan driver, WP7.11 D22; dlopened by path) |
| SPIRV-Tools (KosmicKrisp's, the MoltenVK pin) | `0d6fd73` | Apache-2.0 | https://github.com/KhronosGroup/SPIRV-Tools | build/src/mvk-spirv-tools/LICENSE | Linked statically into KosmicKrisp |
| stefanberger/swtpm | v0.10.2 `32b5a05` | BSD-3-Clause | https://github.com/stefanberger/swtpm | build/src/swtpm/LICENSE | `Helpers/swtpm`, `Frameworks/libswtpm_libtpms.0.dylib` |
| stefanberger/libtpms | v0.10.2 `03ff248` | IBM BSD-3-Clause-style (library, TPM 1.2); TCG BSD-style licence for the TPM 2.0 code, which grants **no patent licence** (`LICENSE`, read 2026-11-24) | https://github.com/stefanberger/libtpms | build/src/libtpms/LICENSE | `Frameworks/libtpms.0.dylib` |
| GLib | 2.90.1 `e05063c` | LGPL-2.1-or-later (some files other licences, `LICENSES/`) | https://gitlab.gnome.org/GNOME/glib | build/src/glib/COPYING, build/src/glib/LICENSES/LGPL-2.1-or-later.txt | `Frameworks/libglib-2.0.0.dylib`, `libgobject`, `libgio`, `libgmodule` (replaceable dylibs) |
| gvdb | `2b42fc7` (GLib's wrap) | LGPL-2.1-or-later | https://gitlab.gnome.org/GNOME/gvdb | build/src/gvdb/COPYING | In `libgio` |
| proxy-libintl | 0.5 `33934de` | LGPL-2.0-or-later | https://github.com/frida/proxy-libintl | build/src/proxy-libintl/COPYING | `Frameworks/libintl.8.dylib` (GLib's gettext stub; replaceable) |
| PCRE2 | 10.49 `6f9d7c1` | BSD-3-Clause (with PCRE2 exception) | https://github.com/PCRE2Project/pcre2 | build/src/pcre2/LICENCE.md | `Frameworks/libpcre2-8.0.dylib` |
| JSON-GLib | 1.10.8 `8273a7d` | LGPL-2.1-or-later | https://gitlab.gnome.org/GNOME/json-glib | build/src/json-glib/COPYING | `Frameworks/libjson-glib-1.0.0.dylib` (replaceable; used by swtpm) |
| OpenSSL | 3.5.9 `45e844f` | Apache-2.0 | https://github.com/openssl/openssl | build/src/openssl/LICENSE.txt | `Frameworks/libcrypto.3.dylib` (libtpms, swtpm) |
| libslirp | 4.9.7 `ce12dcd` | BSD-3-Clause (and the original Slirp licence) | https://gitlab.freedesktop.org/slirp/libslirp | build/src/libslirp/LICENSE, build/src/libslirp/COPYRIGHT | `Frameworks/libslirp.0.dylib` (user-mode network) |
| pixman | 0.46.4 `9cc163c` | MIT | https://gitlab.freedesktop.org/pixman/pixman | build/src/pixman/COPYING | `Frameworks/libpixman-1.0.dylib` |
| libpng | 1.6.59 `cd952f4` | libpng-2.0 | https://github.com/pnggroup/libpng | build/src/libpng/LICENSE | `Frameworks/libpng16.16.dylib` (QEMU screendump) |
| libjpeg-turbo | 3.2.1 `7b49937` | IJG AND BSD-3-Clause AND Zlib | https://github.com/libjpeg-turbo/libjpeg-turbo | build/src/libjpeg-turbo/LICENSE.md, build/src/libjpeg-turbo/README.ijg | `Frameworks/libjpeg.62.dylib` |
| swift-protobuf | 1.41.0 | Apache-2.0 | https://github.com/apple/swift-protobuf | kit/.build/checkouts/swift-protobuf/LICENSE.txt | In the app and `seemlessctl` |
| swift-argument-parser | 1.8.2 | Apache-2.0 | https://github.com/apple/swift-argument-parser | kit/.build/checkouts/swift-argument-parser/LICENSE.txt | In `Helpers/seemlessctl` |
| Rust crates in the guest agent (prost, bytes, windows, windows-sys, serde, serde_json, toml and their dependencies; list and texts in `rust-crates.md`) | `guest/agent/Cargo.lock` | MIT, Apache-2.0, MIT OR Apache-2.0, Unlicense OR MIT (per crate) | https://crates.io | build/release/guest-tools/licenses/rust-crates.md | In `Resources/guest-tools/agent/*.exe` (Windows programs for the VM; `scripts/release/agent_licenses.py` lists every crate linked in) |
| Rust standard library | toolchain 1.99.1 | MIT OR Apache-2.0 | https://github.com/rust-lang/rust | build/release/guest-tools/licenses/rust-std/MIT.txt, build/release/guest-tools/licenses/rust-std/Apache-2.0.txt | In the agent exes |
| LLVM-MinGW runtime (mingw-w64 CRT, LLVM libunwind, compiler-rt builtins) | llvm-mingw 20261202 (`10242c0`) | mingw-w64 runtime: ZPL-2.1 and public domain, some files MIT/BSD; LLVM parts: Apache-2.0 WITH LLVM-exception | https://github.com/mstorsjo/llvm-mingw | build/release/guest-tools/licenses/llvm-mingw/LICENSE.TXT, build/release/guest-tools/licenses/llvm-mingw/COPYING.MinGW-w64-runtime.txt | Statically linked into the agent exes (docs/10 Q12) |

## In use

| Component | Version / SHA | Licence | Source | Used by |
|-----------|---------------|---------|--------|---------|
| microsoft/DirectX-Headers | v1.621.0 `4f308ef` | MIT (`LICENSE`, "Copyright (c) Microsoft Corporation", read 2026-12-13) | https://github.com/microsoft/DirectX-Headers | Build time only: `d3d12*.h` adapted by `scripts/wp76/gen-d3d12-headers.py` for DXMT's native D3D12. Headers, not a Microsoft tool; nothing bundled. Owner approved 2026-12-13 |
| swift-argument-parser | 1.8.2 | Apache-2.0 | https://github.com/apple/swift-argument-parser | `seemlessctl` |
| swift-protobuf | 1.41.0 (`fed2f76`) | Apache-2.0 | https://github.com/apple/swift-protobuf | `SeemlessKit` runtime for the agent protocol; its `protoc-gen-swift` runs at dev time only (`scripts/gen-proto.sh`) |
| prost, prost-derive | 0.14.6 | Apache-2.0 | https://github.com/tokio-rs/prost | Guest agent `proto` crate (ships in the agent) |
| bytes | 1.12.2 | MIT | https://github.com/tokio-rs/bytes | prost runtime dependency (ships in the agent) |
| prost-build, prost-types | 0.14.6 | Apache-2.0 | https://github.com/tokio-rs/prost | Build time only (`proto/build.rs`, `protogen`) |
| protox | 0.10.0 | MIT OR Apache-2.0 | https://github.com/andrewhickman/protox | Build time only: pure-Rust .proto compiler, so no `protoc` is needed |
| windows-sys | 0.61.2 | MIT OR Apache-2.0 | https://github.com/microsoft/windows-rs | Guest agent transport and svc crates: Win32 bindings, Windows target only (WP4.2) |
| windows | 0.62.2 | MIT OR Apache-2.0 | https://github.com/microsoft/windows-rs | The agent's `capture` crate (WP5.4: WGC, D3D11, DXGI bindings; Windows target only) and spike S5 (`spikes/S5-atlas`) |
| LLVM-MinGW runtime (mingw-w64 CRT + LLVM libunwind, compiler-rt builtins) | llvm-mingw 20261202 (`10242c0`) | mingw-w64 runtime: ZPL-2.1 and public domain, some files MIT/BSD (`COPYING.MinGW-w64-runtime.txt`); LLVM parts: Apache-2.0 WITH LLVM-exception | https://github.com/mstorsjo/llvm-mingw, https://github.com/mingw-w64/mingw-w64, https://github.com/llvm/llvm-project | Statically linked into the agent exes (`aarch64-pc-windows-gnullvm`, docs/10 Q12). No Microsoft CRT: the exes import only Windows system DLLs (`api-ms-win-crt-*` / UCRT is part of Windows) |
| serde (derive), serde_json, toml | 1.0.229, 1.0.154, 0.9.12 | MIT OR Apache-2.0 | https://github.com/serde-rs/serde, https://github.com/serde-rs/json, https://github.com/toml-rs/toml | Guest agent `windows-model` only: `rules.toml` and the dump format (WP5.1) |
| osy/vkd3d-proton (`neptune`) | `a8b7cd4` + `patches/vkd3d-proton-npt/` | LGPL-2.1 | https://github.com/osy/vkd3d-proton | D3D12 backend for `NPT_D3D12_LIBRARY_PATH` (WP7.5): `libvkd3d-proton-d3d12.dylib` + `-d3d12core`. Ship as a separately replaceable dylib with source. Its precompiled test shaders (LGPL-2.1 test data) are extracted at build time into the ladder tests (`scripts/d3d12-host/extract-dxil.py`) and the D3D12 bench (`guest/tools/d3d12bench/extract-shaders.py`); generated into `build/`, never committed or shipped |
| dxil-spirv | `7ecda13` (vkd3d-proton submodule) | MIT (`LICENSE.MIT`) | https://github.com/HansKristian-Work/dxil-spirv | Statically linked into d3d12core |
| dxbc-spirv | `d5b0643` (dxil-spirv submodule) | MIT | https://github.com/doitsujin/dxbc-spirv | Statically linked into d3d12core |
| SPIRV-Tools, SPIRV-Headers (vkd3d-proton's) | `199cb20`, `c63848e` / `f88a2d7` | Apache-2.0; SPIRV-Headers MIT-style Khronos licence (`LICENSE`, read 2026-11-24) | https://github.com/KhronosGroup | Build inputs of dxil-spirv / vkd3d-proton |
| Vulkan-Headers | `0e9de56` (vkd3d-proton), `e3b1eec` (MoltenVK) | Apache-2.0 or MIT per file (`LICENSE.md`) | https://github.com/KhronosGroup/Vulkan-Headers | Headers only |
| osy/directx-native | `7258be1` | Apache-2.0 | https://github.com/osy/directx-native | Statically linked into d3d12core (events, shared-resource contract); DXMT links the same revision |
| KhronosGroup/MoltenVK | v1.4.2 `db66022` + `patches/moltenvk/` | Apache-2.0 | https://github.com/KhronosGroup/MoltenVK | `libMoltenVK.dylib`, loaded by vkd3d-proton directly (WP7.5) |
| SPIRV-Cross (MoltenVK's) | `6c09849` | Apache-2.0 | https://github.com/KhronosGroup/SPIRV-Cross | Statically linked into MoltenVK |
| SPIRV-Tools, SPIRV-Headers (MoltenVK's) | `0d6fd73`, `29981f6` | Apache-2.0; MIT-style Khronos licence | https://github.com/KhronosGroup | Statically linked into MoltenVK |
| cereal | `a56bad8` | BSD-3-Clause | https://github.com/USCiLab/cereal | Header-only, compiled into MoltenVK (pipeline cache) |

Transitive Rust crates are listed with licences by
`cargo tree -p proto -p protogen -e normal,build --format "{p} {l}"`; at
WP4.1 every one was MIT, Apache-2.0, Unlicense OR MIT, or carried the
Unicode-3.0 data licence (unicode-ident). What reaches the agent exes (and,
since 2026-12-15, the release's `Resources/guest-tools`) is listed per
release by `scripts/release/agent_licenses.py` (shipped rows above).

## Planned (pinned in `scripts/versions.lock`, not shipped in the app)

| Component | Licence (GitHub metadata, 2026-11-23) | Notes |
|-----------|----------------------------------------|-------|
| HansKristian-Work/vkd3d-proton v3.1 | LGPL-2.1 | S8 spike only; the product uses the neptune fork above |
| utmapp/d3dmetal-native | MIT | Optional; the Apple framework it loads is never bundled |
| osy/kvm-guest-drivers-windows (`neptune`) | BSD-2-Clause | Source of our own driver builds (WP4.6); the app downloads UTM's signed build instead (row below) |
| osy/virtio-win-mesa (`neptune`) | none reported; Mesa is MIT | Must be read before bundling |
| osy/build-mesa | none reported | Build scripts only |
| osy/neptune-protocol | Apache-2.0 | Code generator |
| KhronosGroup/Vulkan-Loader v1.4.357 `5f157b6` + `patches/vulkan-loader/` | Apache-2.0 (`LICENSE.txt`; read 2026-12-20) | x64 `vulkan-1.dll` for x64 Vulkan games in the guest (`guest/tools/vkloader/build.sh`, WP7.11): Windows on ARM's own loader is ARM64X and breaks under x64 hooks (Ubisoft's overlay). Tested beside Rainbow Six Extraction; not yet in the guest tools or the app |

## Build tools (on the Mac, not shipped)

| Tool | Version | Licence | Source | Used for |
|------|---------|---------|--------|----------|
| LLVM-MinGW (mstorsjo/llvm-mingw) | 20261202, tag commit `10242c0ae0aa`, asset `llvm-mingw-20261202-ucrt-macos-universal.tar.xz` SHA-256 `cbf33e0d…` (`scripts/versions.lock`) | ISC (scripts, `LICENSE.txt`); the toolchain is LLVM's Apache-2.0 WITH LLVM-exception, mingw-w64 headers/CRT ZPL-2.1 / public domain | https://github.com/mstorsjo/llvm-mingw | Linker and C runtime for the published guest agent (`aarch64-pc-windows-gnullvm`, docs/10 Q12, owner 2026-12-14). Fetched by `scripts/bootstrap.sh --fetch-llvm-mingw` into `build/toolchains/`; never bundled. The runtime parts it links into the agent: row under "In use" |
| rustup target `aarch64-pc-windows-gnullvm` | toolchain 1.99.1 | MIT OR Apache-2.0 (Rust) | https://rust-lang.org | Rust std for the published agent |
| cargo-xwin | 0.24.1 | MIT (crate metadata) | https://github.com/rust-cross/cargo-xwin | Optional local developer path only (`guest/tools/build-agent.sh --msvc`): its first build downloads Microsoft's CRT/SDK under Microsoft's licence. Never used for published agents (docs/10 Q12); never bundled |
| rustup target `aarch64-pc-windows-msvc` | toolchain 1.99.1 | MIT OR Apache-2.0 (Rust) | https://rust-lang.org | Same (optional) |
| SPIRV-LLVM-Translator | v23.1.3 `db5855d` (`scripts/versions.lock`) | Apache-2.0 WITH LLVM-exception (University of Illinois/NCSA for older files) | https://github.com/KhronosGroup/SPIRV-LLVM-Translator | `build-deps.sh kosmickrisp`: Mesa's `mesa_clc` compiles KosmicKrisp's kernels at build time; nothing of it is in the app |
| SPIRV-Headers (translator's) | `cb42dec` | MIT-style Khronos licence | https://github.com/KhronosGroup/SPIRV-Headers | Same |
| libclc (llvm-project `llvmorg-23.1.5`, `libclc/` only) | `392dfff` | Apache-2.0 WITH LLVM-exception | https://github.com/llvm/llvm-project | Same: OpenCL built-ins for `mesa_clc` |
| Homebrew `llvm` (clang, llvm-config, static LLVM/clang libraries) | 23.1.x (23.1.7 on 2026-12-20) | Apache-2.0 WITH LLVM-exception | https://llvm.org | Same: links `mesa_clc` and compiles libclc; the driver links none of it (`build-deps.sh` fails if it links a non-system library) |
| Homebrew `mingw-w64` (`x86_64-w64-mingw32-widl` only) | Homebrew's current (CI installs it unpinned) | widl: LGPL-2.1-or-later (Wine's IDL compiler) | https://www.mingw-w64.org | `build-deps.sh vkd3d`: vkd3d-proton's `build-widl.txt` generates headers from IDL files with it; nothing of it is in the app |
| Homebrew `glslang` (`glslangValidator`) | 16.x (16.7.0 on the CI runner, 2026-12-21) | BSD-3-Clause and others (Khronos) | https://github.com/KhronosGroup/glslang | `build-deps.sh vkd3d`: compiles vkd3d-proton's internal shaders to SPIR-V at build time; nothing of it is in the app |
| GitHub Actions `actions/checkout`, `actions/cache`, `actions/upload-artifact`, `actions/download-artifact` | v7.0.1, v6.1.0, v7.0.2, v8.0.2, used by commit SHA (`scripts/versions.lock`) | MIT | https://github.com/actions | CI workflows only (`.github/workflows/`, docs/ci-plan.md); they run on GitHub's runners, nothing of them is in the app |

## Downloaded by Windows in the VM, never bundled

| Project | Version | Licence | Source | Used for |
|---------|---------|---------|--------|----------|
| WacOS | build-46 (`629c7985`, asset SHA-256 `70bdbb97…`) | WacOS Source-Available License: personal, non-commercial use; no redistribution or bundling | https://github.com/renzyxx/WacOS | EXPERIMENTAL Mac-style desktop, a VM setup option (docs/03 "Optional: WacOS"). Seemless ships no WacOS file and copies none of its code: with the person's opt-in and licence acceptance, Windows downloads the official release asset, checks its SHA-256 and runs WacOS's own installer. Apple fonts, sounds and icons in that package are WacOS's, under their owners' terms. |

## Downloaded by the app on the user's Mac, never bundled

| Project | Version | Licence | Source | Used for |
|---------|---------|---------|--------|----------|
| UTM's signed Neptune guest graphics driver (`viogpu3d-arm64x-signed.zip`: `viogpu3d` WDDM KMD + Triton UMD + Vulkan ICD) | v0.6 (tag on `d25bb08c`, the `win-kmd` pin), asset SHA-256 `723131a1…` (`neptune-drivers` in `scripts/versions.lock`) | Built from osy/kvm-guest-drivers-windows (BSD-2-Clause as GitHub reports it) and osy/virtio-win-mesa (Mesa, MIT); the zip carries no licence file. Signed by Turing Software LLC (EV) with a Microsoft attestation catalog (docs/01 D12) | https://github.com/utmapp/viogpu-wddm/releases/tag/v0.6 | The 3D display driver injected into Windows at install (owner decision Q13, 2026-12-14). The app downloads it from GitHub on first run, checks size and SHA-256 before use and unpacks it into `<storage root>/guest-drivers` (kit `GuestDriverInstaller`); `scripts/release/audit-bundle.sh` fails if a driver file is in the app |
| virtio-win (Fedora's signed build), only `NetKVM` and `vioserial` for Windows 11 ARM64 | 0.1.302-1 (2026-08-27, drivers 100.103.104.30200), `virtio-win-0.1.302-1.noarch.rpm` SHA-256 `2f58eea0…`, 297,008,245 bytes (`virtio-win` in `scripts/versions.lock`) | BSD-3-Clause (`usr/share/doc/virtio-win/virtio-win_license.txt` in the RPM: Red Hat, Google, Virtuozzo, IBM); catalogs signed by Microsoft Windows Hardware Compatibility Publisher | https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/ (source: https://github.com/virtio-win/kvm-guest-drivers-windows) | Network (NetKVM) and the agent channel (vioserial) injected into Windows at install (owner, 2026-12-14: "Download, like Q13"; the RPM over the 837 MB ISO). The app downloads the RPM on first run, checks size and SHA-256, unpacks its driver tree in a scratch folder and keeps only `by-driver/{NetKVM,vioserial}/w11/ARM64` (no `.pdb`) plus the licence text in `<storage root>/guest-drivers`; nothing is bundled |

## Formats implemented from public specifications

| Format | Specification | Used by | Notes |
|--------|---------------|---------|-------|
| exFAT | Microsoft "exFAT file system specification" (published 2019) | Seemless's game disk (S7, WP6.9e): kit writes exFAT metadata for a Mac game folder and reads back the guest's changes | Our own code, no third-party source. Owner chose exFAT 2026-12-15. **The patent position of an independent implementation has not been checked.** Microsoft published the specification in 2019 and pledged its exFAT patents to the Open Invention Network; that is not legal advice and has not been verified for Seemless. |

## Never bundled

Windows media, product keys, Microsoft tools (DISM, oscdimg, ADK),
Apple's `D3DMetal.framework`, Tiny11 Builder code or binaries (no licence).
