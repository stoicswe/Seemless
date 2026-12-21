# 02 — VM runtime

The runtime is "QEMU with exactly one configuration". All knobs live in
`SeemlessKit`; only the settings listed under "User-editable settings" below
can be changed, and only while the VM is stopped.

## Building the host stack

Everything installs into `build/prefix`. `scripts/build-deps.sh` must be
idempotent and pin every source by commit SHA in `scripts/versions.lock`.
Every component is built with `MACOSX_DEPLOYMENT_TARGET=26.0` (D10); without
it clang targets the build machine's SDK and the result will not run on
older macOS 26 releases.

Build order (from UTM's Triton post, which is the authoritative recipe —
read it before starting, link in [11-references.md](11-references.md)):

1. ANGLE (Metal backend) and libepoxy
2. DXMT (UTM fork, built as a native macOS dylib with shared texture/fence exports),
   since WP7.10b part 2 (D3c, 2026-12-14) DXMT's umbrella: UTM's pin +
   `patches/dxmt-d3d12/` gives D3D11, DXGI and **D3D12** on Metal 4 in one
   `libdxmt-native.dylib`, the app's default D3D12; Apple's Metal Shader
   Converter (owner-installed, bundled in releases) is its DXIL front end
3. MoltenVK (host Vulkan driver: the vkd3d-proton fallback, and Venus)
4. vkd3d-proton built as a native macOS arm64 library against MoltenVK (the
   per-VM fallback D3D12 until real titles run on DXMT, see 04)
   - optional, not bundled: d3dmetal-native (x86_64) for a user-supplied `D3DMetal.framework`
5. virglrenderer (`utmapp/virglrenderer`, `macos-next`) with venus + neptune
6. swtpm + libtpms
7. QEMU (`utmapp/qemu`, `utm-edition`) + `patches/qemu/*.patch`

Libraries QEMU and swtpm link (P1, owner 2026-11-24: build from source)
come first, also from pinned sources: PCRE2, GLib (with its gvdb and
proxy-libintl subprojects; libffi and zlib from the macOS SDK), JSON-GLib,
OpenSSL 3.5, libslirp, pixman, libpng and libjpeg-turbo. These, libtpms,
swtpm and QEMU build "hermetically": pkg-config sees only `build/prefix` and
the SDK's own `.pc` files, never Homebrew's bottles (which on a newer macOS
need that newer macOS, docs/10 L1). Homebrew supplies only build tools.

QEMU features left out, so their libraries are not in the app (owner,
2026-11-24, option A): `--disable-gnutls` (TLS for VNC, migration and
chardevs; LUKS disk encryption; also nettle/gcrypt off), `--disable-sdl`
(`-display sdl`), `--disable-libusb` (USB host passthrough), and
`--disable-zstd` (zstd qcow2 clusters and migration compression). Seemless
uses none of them: the display is cocoa or `seemless`, qcow2 uses zlib, and
the emulated USB devices (xhci, keyboard, tablet, storage, audio) need no
host library. swtpm is built `--without-gnutls` with
`patches/swtpm/0001` (its certificate tools `swtpm_cert`/`swtpm_localca`
are skipped; Seemless runs only `swtpm socket`) and `--disable-tests`
(its tests are never run, and enabling them makes configure require
expect, GNU gawk and socat).

Implemented by `scripts/build-deps.sh` (S1, 2026-11-23): it builds this order
with the deviations listed in `docs/spikes/S1-host-stack-build.md`, and
`scripts/smoke-qemu.sh` boots the result to firmware. For release, configure
QEMU with `--disable-tcg` (HVF only) to avoid the `allow-jit` entitlement.

## Baseline command line

Known-good starting point, taken from UTM's published Triton run instructions
and extended. `VMConfig.qemuArguments()` must generate this and a snapshot
test must pin it.

```
qemu-system-aarch64
  -name seemless -nodefaults -no-user-config
  -machine virt,highmem=on,x-oem-id=APPLE,x-oem-table-id=<hw.model>[,x-hypervisor-vendor-id=]   # identity, D21; vendor id with patch 0005
  -accel hvf,ipa-granule-size=0x1000
  -cpu host
  -smp cpus=N,sockets=1,cores=N,threads=1
  -m <MiB>
  -drive if=pflash,format=raw,unit=0,readonly=on,file=<prefix>/share/qemu/edk2-aarch64-code.fd
  -drive if=pflash,format=raw,unit=1,file=<vm>/efi_vars.fd
  -device virtio-ramfb-gl,hostmem=8G,blob=true,venus=true,neptune=true,max_outputs=2
  -display seemless,gl=es,service=app.seemless.display.<hash of run dir>   # patches/qemu/0001; `cocoa,gl=es` until WP3.2
  -device nvme,drive=sys,serial=<seeded>[,model=APPLE SSD,firmware-rev=<Mac SSD's>]   # model with patch 0004
  -drive if=none,id=sys,file=<vm>/system.qcow2,format=qcow2,discard=unmap,cache=writethrough,aio=threads
  -device qemu-xhci,id=usb
  -device usb-kbd -device usb-tablet                   # see input notes
  -netdev vmnet-shared,id=n0  (fallback: user,id=n0)
  -device virtio-net-pci,netdev=n0,mac=<stable>
  -device virtio-serial-pci
  -chardev socket,id=agent,path=<run>/agent.sock,server=on,wait=off
  -device virtserialport,chardev=agent,name=app.seemless.agent.0
  -chardev socket,id=bulk,path=<run>/bulk.sock,server=on,wait=off
  -device virtserialport,chardev=bulk,name=app.seemless.bulk.0
  -chardev socket,id=tpm,path=<run>/swtpm.sock
  -tpmdev emulator,id=tpm0,chardev=tpm -device tpm-tis-device,tpmdev=tpm0
  -audiodev coreaudio,id=a0 -device usb-audio,audiodev=a0   # or virtio-sound, see below
  -smbios file=<run>/smbios-type0.bin -smbios type=1,… -smbios type=2,… -smbios file=<run>/smbios-type3.bin
  -smbios type=4,… -smbios type=17,…               # this Mac's identity (HardwareIdentity, D21)
  -rtc base=localtime
  -qmp unix:<run>/qmp.sock,server=on,wait=off       # owner (VMProcess)
  -qmp unix:<run>/ctl.sock,server=on,wait=off       # other controllers (VMRemote)
  -chardev socket,id=seemless-input,fd=0            # guest input: stdin is a socketpair end VMProcess holds
  -mon chardev=seemless-input,mode=control          #   (patch 0006: input only here; docs/spikes/real-input-only.md)
  -S                                                    # start paused; app sends `cont`
```

Environment for the QEMU process (from UTM's recipe):
`ANGLE_DEFAULT_PLATFORM=metal`, `DYLD_FALLBACK_LIBRARY_PATH=<prefix>/lib:<angle>`,
and `D3DMETAL_FRAMEWORK_PATH` when D3DMetal is selected.

### Notes on each choice

| Area | Choice | Reason / caveat |
|------|--------|-----------------|
| Machine | `virt`, GICv3 | UTM 5.0 notes GICv3 is always used now and is faster |
| HVF | `ipa-granule-size=0x1000` | UTM fork option; Windows expects 4K pages while Apple silicon hosts use 16K. Treat as required |
| CPU | `-cpu host`; default vCPUs = performance-core count, capped at 8 | Never give efficiency cores' worth of vCPUs to a game; see 08 |
| RAM | Default `min(8 GiB, half of host)`; 4 GiB floor | virtio-balloon later for reclaim |
| Firmware | edk2 aarch64, separate vars file per VM: a zeroed 64 MiB file (QEMU ships no aarch64 vars template; S1) | Secure Boot variant only when D12 is resolved |
| Boot disk | NVMe | Windows has an inbox NVMe driver, so WinPE needs **no injected storage driver**. This is what makes the image pipeline in 03 simple |
| Disk format | qcow2 on APFS | Snapshots and the golden-image overlay model need it. Benchmark raw vs qcow2 in M7 |
| GPU | `virtio-ramfb-gl` with `venus=true,neptune=true` | ramfb gives firmware/WinPE a framebuffer before drivers load. `max_outputs=2` for the atlas (verify the UTM fork supports it on this device: spike S5) |
| Network | `vmnet-shared` preferred, slirp fallback | vmnet needs either root or the `com.apple.vm.networking` entitlement, which Apple grants restrictively. Ship slirp as the default until that is resolved; slirp is fine for most apps but has no inbound and ICMP quirks |
| TPM | swtpm over unix socket | Lets Windows see TPM 2.0 without registry bypasses |
| Audio | `usb-audio` on `-audiodev coreaudio`, always on (inbox USB Audio driver; build 26300 lists it as "Speakers, 2- Audio Device", default device, P2 2026-11-24) | Evaluate `virtio-sound` + viosnd for latency in M7 |
| Input | `usb-tablet` for absolute, plus a relative mouse for game mode | virtio-input has lower overhead but needs a guest driver (vioinput); evaluate in M7 |
| Clock | `-rtc base=localtime` | Windows assumes local-time RTC; agent also resyncs time after resume |

## User-editable settings

`VMConfig` (`vms/<name>/config.json`). Fields added later decode with
defaults, so old configs keep loading. Edited through `VMManager.update`
(app settings sheet, `seemlessctl vm set`), which refuses changes while the
VM runs, grows the disk when `diskSizeGiB` rises and refuses to shrink it.

| Setting | Values | Effect on the command line |
|---------|--------|----------------------------|
| CPU, RAM, disk | validated against the host | `-smp`, `-m`, `qemu-img resize` |
| Graphics backend | `dxmt` / `d3dmetal` | `NPT_BACKEND` |
| Direct3D 12 (with `dxmt`) | `dxmt` (default) / `vkd3d-proton` (fallback) | `NPT_D3D11_LIBRARY_PATH` + `NPT_DXGI_LIBRARY_PATH` = DXMT's umbrella; `NPT_D3D12_LIBRARY_PATH` = the umbrella or vkd3d-proton (internal variables the app sets; docs/01 D17) |
| Direct3D 12 submission (DXMT) | `metal4` (default) / `metal3` | `DXMT_D3D12_METAL4` (internal) |
| Network | user / vmnet-shared / none, plus loopback port forwards | `-netdev` |
| Boot order | `disk-first` (default) / `removable-first` | `bootindex` on the NVMe disk and USB drives; edk2 reads it from fw_cfg |
| Firmware menu wait | 0–30 s (default 0) | `-boot menu=on,splash-time=<ms>`; shows edk2's "Start boot option" countdown (checked by screendump, 2026-11-23) |
| TPM 2.0 | on (default) / off | off drops the TPM devices and swtpm is not started (`RunningVM.swtpmPID` = 0) |
| Attached media | ISOs (USB CD-ROM) and raw images (USB disk), absolute paths | persisted drives `m0`, `m1`… come before per-launch drives |
| Hardware identity | **No setting** (owner, 2026-12-19, D21): always the Mac it runs on, read at every start (`HostHardware`; `HardwareIdentity`, docs/spikes/vm-identity.md). Only a per-VM seed for serials/UUID is stored | `-smbios type=1,2,4,17` + `-smbios file=` for types 0 and 3 (written into the run directory), `-machine virt,x-oem-id=APPLE,x-oem-table-id=<model>`, `nvme,serial=…` and, when QEMU has `patches/qemu/0004`, `model=APPLE SSD,firmware-rev=…`; with `patches/qemu/0005`, `virt,x-hypervisor-vendor-id=` (Windows then reports no hypervisor). Serials and UUID from the seed (or, for a VM without one, from its MAC). Another Mac or a firmware update changes what Windows sees; another Mac may trigger reactivation |
| Shared folders | later (S7) | |

Per-launch only (`LaunchOptions.bootKeys`): **firmware setup** presses Escape
for 8 s after the vCPUs start, which opens the edk2 front page (Device
Manager, Boot Manager, Boot Maintenance Manager; checked by screendump);
**CD prompt** presses Space for 40 s to answer "Press any key to boot from
CD". Maintenance actions on a stopped VM: reset UEFI variables (blank 64 MiB
vars file), clear TPM (empty state dir).

Note: the edk2 build from UTM's QEMU fork shows UTM's logo at boot. Replace
it with our own firmware build before any release (docs/10).

## Host stack inside the release app (WP8.1)

Development runs use `build/prefix`. A release `Seemless.app`
(`scripts/package-release.sh`, runbook `docs/release.md`) carries the whole
stack: `Contents/Helpers/` (qemu-system-aarch64, qemu-img, swtpm,
virgl_render_server, seemlessctl), `Contents/Frameworks/` (every dylib,
found by `@rpath`), `Contents/Resources/qemu/` (firmware and ROMs) and
`Contents/Resources/image/` (answer files, scripts, recipes).
`HostStack.locate()` prefers an explicit prefix (`seemlessctl --prefix`, the
app's Host stack folder setting or `--prefix` launch argument; no environment
variable, docs/01 D17), then the enclosing app
bundle, then `build/prefix`. In the bundle layout the command line gains
`-L Contents/Resources/qemu` after `-no-user-config`, and the environment
drops `DYLD_FALLBACK_LIBRARY_PATH` and adds `RENDER_SERVER_EXEC_PATH`.

## Storage layout on the host

```
~/Library/Application Support/Seemless/
├── images/
│   └── win11-<build>-<recipehash>/base.qcow2     # golden image, read-only once sealed
├── vms/default/
│   ├── config.json                               # VMConfig
│   ├── system.qcow2                              # overlay backed by base.qcow2
│   ├── efi_vars.fd
│   ├── tpm/                                      # swtpm state
│   └── state/                                    # suspend-to-disk (migration file)
├── cache/                                        # downloaded ISOs, guest tools
└── run/<pid>/                                    # sockets (keep paths under 104 bytes)
```

- One VM in v1. The layout allows more later without migration.
- "Reset Windows" = delete `system.qcow2`, recreate overlay. User files should
  be steered to the shared folder so a reset is cheap.

## Lifecycle

`SeemlessKit.VMProcess` is a state machine; every transition is logged.

```
stopped → starting → running ⇄ paused
                        │
                        ├→ suspending → suspended → resuming → running
                        └→ stopping → stopped
              any state → crashed
```

| Operation | Mechanism |
|-----------|-----------|
| Start | Launch swtpm, launch QEMU with `-S`, connect QMP, negotiate capabilities, `cont` |
| Graceful stop | Agent `Shutdown` request; fall back to QMP `system_powerdown`; hard `quit` after timeout |
| Pause/resume | QMP `stop` / `cont`. Pause automatically after N minutes with no guest windows open (configurable) |
| Suspend to disk | **Guest hibernate** (Windows `shutdown /h`, triggered by the agent in M4), then quit; resume is a normal start that boots from `hiberfil.sys`. **Decided by S6 (2026-11-23)**: QEMU snapshot and migrate-to-file are blocked with the 3D driver loaded (`virgl is not yet migratable`, plus non-migratable `nvme` and `usb-audio`). Hibernate does not depend on QEMU device state. Its resume with the 3D driver is not yet validated. Short pauses stay QMP `stop`/`cont` in RAM (~0.2 ms, lost if QEMU exits). See `docs/spikes/S6-fast-resume.md` |
| Snapshots | qcow2 internal snapshots via QMP (UTM 5.0 ships this for QEMU VMs) |
| Crash handling | Helper detects child exit; app shows a recoverable error with logs; render-server crashes are reported separately and should not stop the VM |
| Implemented (M1) | `VMProcess` (owner) and `VMRemote` (other processes, via `vms/<name>/running.json`); stop escalates ACPI power button → QMP `quit` → SIGTERM → SIGKILL; restart = QMP `system_reset`; the last 5 QEMU logs are kept in `vms/<name>/logs/`. CLI: `seemlessctl vm run|status|pause|resume|restart|stop` |
| `VMManager` | One actor over every VM in a storage root: list, status (owned by this process or started elsewhere), start/pause/resume/reset/stop, settings, media, firmware/TPM reset, snapshots. Used by the app and the CLI's `vm set`/`media`/`firmware` commands. Each VM started by one process gets its own `run/<pid>/<id>/` |

### Network link

Owner requests (2026-11-24): a quick way to take a VM off the network,
and an offline first setup.

- **Connect / disconnect:** QMP `set_link` on the netdev `n0`. That also
  takes the virtio-net NIC's link down, so Windows shows "Network cable
  unplugged" and stops all traffic, while its network settings stay as they
  are. QEMU has no query for link state, so `NetworkLink` records it in the
  run directory (`network-link`). Every start begins connected.
  - App: Machine ▸ Disconnect from Network / Connect to Network (⌥⌘I).
  - CLI: `seemlessctl vm network status|connect|disconnect`.
  - Verified on a Windows 11 VM (2026-11-24): the tray icon changed to "not
    connected" on disconnect and back to wired on connect.
- **Offline first setup:** the image build saves new VMs with
  `VMConfig.offlineUntilSetupDone`. While it's set, each start unplugs the
  cable before the vCPUs run, so the licence page and first sign-in happen
  offline. `VMManager.finishOfflineSetup` plugs it in and clears the flag:
  - automatically, when the guest agent reports a signed-in desktop
    (WP4.4: `AgentLink`, run by `vm run` and by the app's `VMManager.start`;
    docs/06 "Session and system"). Verified on VM wp42 (2026-11-24): the
    cable went in ~15 s after QEMU started, at the auto sign-in;
  - by hand, with Connect to Network or `seemlessctl vm network finish-setup`.

  The build itself still runs with no network device at all (docs/03).

## QMP client

Implemented (M1): `kit/Sources/SeemlessKit/QMPClient.swift`, a minimal async
Swift actor rather than QEMU's QAPI C bindings: newline-delimited JSON,
`execute`/`return`/`error` correlation by `id`, and an `AsyncStream` of
events (`SHUTDOWN`, `STOP`, `RESUME`, ...). Lessons from building it:

- **Three QMP monitors.** QEMU serves one client per monitor, so the owner
  (`VMProcess`) uses `qmp.sock` and every other controller (`VMRemote`, a
  second `seemlessctl`) uses `ctl.sock` for short connections. Zen mode
  sends input for as long as it runs, so it has its own monitor
  (2026-11-24: holding `ctl.sock` locked `vm stop` and the app out). Since
  2026-12-15 that monitor is `seemless-input`, inherited as QEMU's stdin
  (no path on disk), and QEMU patch 0006 refuses guest input
  (`input-send-event`, `send-key`, HMP `sendkey`/`mouse_*`, `input-barrier`)
  on every other monitor. `VMProcess.openGuestInput()` hands out
  in-process leases; `VMManager.guestInput` refuses VMs the app did not
  start. Real peripherals only: docs/spikes/real-input-only.md.
- **Never block the Swift concurrency pool on a socket.** `FileHandle.bytes`
  does, and a handful of idle connections then starve all other tasks. Socket
  reads run on a dedicated thread (`LineReader`).
- **Waits with timeouts must be cancellable.** A task group waits for every
  child, so racing an uncancellable continuation against a timer never times
  out. Use one continuation resumed by whichever event comes first.

## Patches we expect to carry on QEMU

Keep each as an independent, minimal patch file with a header explaining why.

| Patch | Purpose | Milestone |
|-------|---------|-----------|
| `ui/seemless` display backend ✅ (`patches/qemu/0001`, WP3.1) | Export each scanout as a ring of IOSurfaces (Mach send rights, bootstrap name), frame/cursor/pointer events, size requests. Input stays on QMP `input-send-event` | M3 |
| Cursor shape/visibility/hotspot events ✅ (in `0001`: CURSOR, MOUSE) | Host draws the real Mac cursor; needed for seamless and game-mode capture detection | M3 |
| virtio-serial: give a throttled port's buffer back on close ✅ (`patches/qemu/0003`) | A guest write that raced a host disconnect was detached, never completed: the agent hung after `tools update` until a VM reset (docs/06 "Tools update hang") | M4 |
| nvme `model` / `firmware-rev` properties ✅ (`patches/qemu/0004`) | "Present as a physical PC": the disk's name instead of "QEMU NVMe Ctrl". Kit uses them only when the binary has them (`HostStack.qemuFeatures`, `-device nvme,help`) | M4 |
| virt `x-hypervisor-vendor-id` property ✅ (`patches/qemu/0005`) | "Present as a physical PC": an empty FADT Hypervisor Vendor Identity, so Windows on arm64 stops reporting a hypervisor ("Virtual machine: Yes"). Kit uses it only when the binary has it (`-machine virt,help`) | M4 |
| vCPU thread QoS | Set `QOS_CLASS_USER_INTERACTIVE` on vCPU threads | M7 |
| Emulated Xbox 360 USB controller (`usb-xinput`) | Windows binds its inbox XUSB driver; host feeds it from GameController.framework | M7 |

Anything larger than this list should be questioned: prefer solving it in the
agent or the app.
