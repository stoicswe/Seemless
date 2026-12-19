# Spike: VM identity (always this Mac; was "Present as a physical PC")

Owner request, 2026-12-14: developers should be able to test their software
in the VM as if it ran on a normal PC. This note lists every signal by which
Windows software on a Seemless VM can tell it is virtual, says for each one
whether we change it, at what cost and risk, and records what the shipped
option does, checked in a guest.

**Scope and limits.** This is a generic compatibility and testing feature.
It changes the *reported hardware identity*; it is not undetectable and is
not meant to be. Nothing here targets, was tested against, or documents a
bypass for a specific anti-cheat, DRM, licence-enforcement or security
product. Some software's terms forbid running in a VM; the option does not
change that. The setting's description in the app and CLI says so
(`HardwareIdentity.summary`).

## Result

- **Always this Mac, no setting** (owner, 2026-12-19, D21: "It will ALWAYS
  be Mac hardware being reported, based on the mac hardware it is really
  running"; "The user will not be able to override this"). Every VM start
  reads the host (`HostHardware`) and Windows sees Apple, the Mac's model,
  chip, firmware, memory and SSD ("This Mac" below). There is no switch,
  profile or override in the app, `vm set` or `config.json`; VM Settings ▸
  Hardware Identity and `vm show` only display the values.
- What stays per VM is `config.json`'s `hardwareIdentity.seed` (32 hex
  digits, random at create): serials and the SMBIOS UUID are derived from it,
  stable across starts, different between VMs, and never the Mac's. A VM
  from before the seed existed derives one from its MAC address
  (`HardwareIdentity.effectiveSeed`), so it needs no migration.
- **History.** 2026-12-14 shipped "Present as a physical PC": a per-VM
  switch, off by default, with a fictional "Contoso" laptop/desktop
  (`--physical-pc`, `--identity-profile|manufacturer|model|mac-oui|new-serials`).
  All of that was removed on 2026-12-19. Old configs still load: the switch,
  profile, overrides and NIC OUI are ignored, the seed is kept, so a VM that
  had Contoso keeps its serials and UUID and only the names change. The NIC
  keeps the VM's own `02:…` MAC.
- It sets SMBIOS (system, board, chassis, BIOS, processor, memory), the ACPI
  OEM ID and OEM table ID, the system disk's serial and (with
  `patches/qemu/0004`) model and firmware revision. Everything is QEMU
  command-line options plus two SMBIOS structures handed over as files
  (`-smbios file=`), except the disk model, which needed one small QEMU
  patch (`patches/qemu/0004`, hw/nvme only). Kit asks the QEMU binary
  whether it has the patch (`HostStack.qemuFeatures`), so a stack without
  it still starts; the disk then keeps "QEMU NVMe Ctrl".
- **Hypervisor flag** (added 2026-12-14): Windows on arm64 reports
  "Virtual machine: Yes" (Task Manager), `HypervisorPresent = True` and
  "A hypervisor has been detected" because QEMU writes `QEMU` into the
  FADT's Hypervisor Vendor Identity field. A second small patch
  (`patches/qemu/0005`, hw/arm/virt + hw/acpi) adds
  `virt,x-hypervisor-vendor-id=`; kit leaves the field empty when the binary
  has the patch (`-machine virt,help`), and Windows then reports
  `HypervisorPresent = False` ("Hypervisor flag" below). It hides the flag
  only: the VM is still easy to tell from the devices, firmware and timing.
- **Scope and limits** are unchanged: this changes the reported hardware
  identity; it is not undetectable and not meant to be. Nothing here
  targets, was tested against, or documents a bypass for a specific
  anti-cheat, DRM, licence-enforcement or security product. Some software's
  terms forbid running in a VM; this does not change that
  (`HardwareIdentity.summary`).
- `seemlessctl vm probe-identity --out x.txt` boots a stopped VM, runs a
  read-only PowerShell probe in the guest (WMI, registry, raw ACPI/SMBIOS
  headers, PnP devices, services, systeminfo), powers it off and lists the
  lines that still name a VM.
- **When the Mac changes.** The identity is computed at every start. A VM
  copied or moved to another Mac reports that Mac at its next start:
  Windows sees a new motherboard (model, board, CPU, BIOS, ACPI IDs) with
  the same serials and UUID, and may ask to be activated again; software
  that ties licences or bans to hardware (some anti-cheat) may notice. A
  macOS update that changes the Mac's system firmware changes the BIOS
  version string, like a firmware update on a PC. The first start of an
  existing VM after 2026-12-19 is the same kind of change (QEMU or Contoso
  → Mac): take a `seemlessctl disk snapshot` first.

## This Mac

Owner, 2026-12-19: "improve the VM to report the real Mac hardware
specifications in the VM, rather than the completely fake specs". The
identity fills these fields from the host (`HostHardware`,
`kit/Sources/SeemlessKit/HostHardware.swift`), read once per process with
sysctl and the IORegistry (no environment variables, D17). Values that are
missing or not a valid SMBIOS string fall back as listed.

| Field (where Windows shows it) | Source on the Mac | Example (this Mac, MacBook Pro M3) | Fallback |
|---|---|---|---|
| SMBIOS type 1 manufacturer, type 2/3, BIOS vendor (System Information, Settings ▸ About, `Win32_ComputerSystem`) | fixed | `Apple Inc.` | — |
| Type 1 product = model (`Win32_ComputerSystem.Model`, systeminfo) | IODeviceTree `/product` `product-name` | `MacBook Pro (14-inch, Nov 2023)` | model identifier, then `Mac` |
| Type 1 version and SKU | `hw.model` | `Mac15,3` | `Mac` |
| Type 1 family | marketing name before ` (` | `MacBook Pro` | `Mac` |
| Type 2 board product / version | IODeviceTree `/` `target-type` / `hw.model` | `J504` / `Mac15,3` | model identifier |
| Type 3 chassis type | from the marketing name | `0x0A` Notebook (iMac `0x0D` All in One, Mac mini `0x23` Mini PC, others `0x03` Desktop) | Desktop |
| Type 0 BIOS version (`Win32_BIOS`, systeminfo) | IODeviceTree `/chosen` `system-firmware-version` | `mBoot-20457.80.49.0.1` | `1.0` |
| Type 0 BIOS date | build date of the running macOS (`kern.version`), whose release carries the Mac's firmware; the Mac publishes no firmware date | `12/04/2026` | no date string |
| Type 0 BIOS release major.minor | — | `0xFF.0xFF` (not given) | — |
| Type 4 processor (Task Manager, `Win32_Processor.Name`) | `machdep.cpu.brand_string` | `Apple M3` | `ARM Processor` |
| Type 4 max/current speed (MHz) | highest entry of the CPU clusters' `pmgr` tables `voltage-states1-sram`/`voltage-states5-sram` | `4056` (in SMBIOS; Windows on arm64 still shows ~1000 MHz) | left to QEMU |
| Cores / memory size | the VM's `cpus`/`memory` (unchanged: what the VM really has) | 6 cores, 8 GiB | — |
| Type 17 memory manufacturer / locator (`Win32_PhysicalMemory`) | `/chosen` `dram-vendor` / `dram-type` | `Micron` / `LPDDR5 0` | `Apple Inc.` / `LPDDR5` |
| ACPI OEM ID / OEM table ID | fixed / `hw.model` | `APPLE ` / `MAC153  ` | — |
| NVMe model (Device Manager, `Get-PhysicalDisk`; needs 0004) | internal `IONVMeController` model, capacity code dropped | `APPLE SSD` (host: `APPLE SSD AP2048Z`; the VM's disk is not 2 TB) | `<manufacturer> SSD` |
| NVMe firmware revision | its `Firmware Revision` (8 chars) | `591.40.3` | `1.0` |
| Serials (system, board, chassis, disk), SMBIOS UUID | the VM's seed | per VM | — |

**Privacy.** Only model-wide facts are read. `HostHardware` never reads the
Mac's serial number (`IOPlatformSerialNumber`), hardware UUID
(`IOPlatformUUID`), provisioning UDID, region (`region-info`) or order
number (`model-number`), nor the SSD's serial, so none of them can reach the
guest (which is untrusted). Every serial and the UUID come from the VM's
seed.

**Not changed (no honest way, or off limits):** display names (Windows
shows "Generic Monitor (QEMU Monitor)": the EDID comes from virtio-gpu,
which we do not patch); the CPU clock Windows shows (~1000 MHz: it ignores
SMBIOS type 4's speeds on arm64); the GPU, NIC and serial device names
(signed drivers bind to them); no battery, camera, Wi-Fi or other device
the VM does not have is added.

**Follows the host:** see "When the Mac changes" above. `vm show` prints
the values, and the probe's `Win32_*` lines show them in the guest.

## Signals

Cost: what it takes to change. Risk: what can break. "Changed" means by the
shipped option.

### Firmware tables

| Signal | Stock value (QEMU 10.0.12, `virt`) | Changed? | How / cost | Risk |
|--------|------------------------------------|----------|------------|------|
| SMBIOS type 1 system: manufacturer, product, version, serial, UUID, SKU, family | `QEMU`, `QEMU Virtual Machine`, `virt-10.0`, empty serial, UUID all zero | **Yes** | `-smbios type=1,…` | Reactivation (hardware ID change). UUID must stay stable per VM: seeded |
| SMBIOS type 2 board | `QEMU`, `QEMU Virtual Machine`, `virt-10.0` | **Yes** | `-smbios type=2,…` | Same |
| SMBIOS type 3 chassis: manufacturer, **type**, serial | `QEMU`, type 0x01 "Other" (hardcoded) | **Yes** | QEMU cannot set the chassis type: we pass our own type 3 structure (`-smbios file=`, `SMBIOSBlob.type3`): 0x0A Notebook or 0x03 Desktop | Low |
| SMBIOS type 0 BIOS: vendor, version, date | QEMU builds none; edk2 adds its own (`EDK II`, `edk2-stable…`/UTM build, date) | **Yes** | Our own type 0 structure (`SMBIOSBlob.type0`); QEMU's `-smbios type=0` would set the strings but always sets the **"virtual machine" characteristic bit** (ext. byte 2 bit 4, hardcoded `0x14`), so the file route is the only one without a patch | Low; edk2 uses a type 0 from QEMU when present |
| SMBIOS type 0 "VM" characteristic bit | Set by QEMU when it builds type 0 | **Cleared** | Same file | Low |
| SMBIOS type 4 processor: manufacturer, version | `QEMU`, `virt-10.0` | **Yes**: the host's real chip (`Apple`, e.g. `Apple M4 Pro`, `machdep.cpu.brand_string`), which is what `-cpu host` shows in MIDR anyway | `-smbios type=4,…` | Low |
| SMBIOS type 17 memory: manufacturer, locator | `QEMU`, `DIMM 0` | **Yes**: the Mac's DRAM vendor and type (`Micron`, `LPDDR5 0`) | `-smbios type=17,…` | Low |
| ACPI OEM ID / OEM table ID in every table header | `BOCHS ` / `BXPC    ` | **Yes** (`APPLE `, the model identifier, e.g. `MAC153  `) | `-machine virt,x-oem-id=…,x-oem-table-id=…` (QEMU property marked `x-`, i.e. unstable; pinned version) | Low. `x-` properties can be renamed upstream: the snapshot test pins our use |
| ACPI creator ID | `BXPC` (aml-build.c, hardcoded) | No | QEMU patch in `hw/acpi/aml-build.c` | Low, but a patch in shared ACPI code for a field few tools read |
| ACPI device IDs in the DSDT | `QEMU0002` (fw_cfg), `LNRO0005` (virtio-mmio), `ACPI0007`, … | No | QEMU patch; Windows shows `QEMU0002` as an "unknown device" hardware ID | Medium: device IDs are what drivers bind to |
| UEFI firmware vendor (EFI system table), boot logo | `EDK II`; UTM's logo (docs/02) | No | Our own edk2 build (planned before release, docs/10); vendor string is a build define | Low; but a firmware build of our own is its own work package |
| fw_cfg device | Present (`QEMU0002`) | No | Inherent to `virt` + edk2 | — |

### Devices

| Signal | Stock value | Changed? | How / cost | Risk |
|--------|-------------|----------|------------|------|
| NVMe disk model (Identify MN) | `QEMU NVMe Ctrl` | **Yes**, with `patches/qemu/0004` (`APPLE SSD`) | Patch: `model`/`firmware-rev` properties on `nvme` (29 lines). Without it the string stays | Windows re-enumerates the disk once under the new hardware ID; stornvme binds by PCI class, so boot is unaffected (checked on wp42) |
| NVMe firmware revision | QEMU version (`10.0.12`) | **Yes** with 0004 (the Mac SSD's firmware revision) | Same patch | Same |
| NVMe serial | `seemless0` (ours) | **Yes**: 16 hex digits from the seed | `nvme,serial=` (no patch) | Same re-enumeration |
| NVMe PCI IDs / NVMe IEEE OUI | `1B36:0010` (Red Hat/QEMU), OUI 52:54:00 | No | `use-intel-id=on` would claim Intel's IDs: we do not borrow a real vendor's IDs | — |
| NIC MAC | `02:xx:…` (locally administered, ours) | No (a user OUI option existed 2026-12-14 to 12-19; removed with D21) | `virtio-net-pci,mac=` | Every universally administered OUI belongs to a real vendor, so Seemless picks none by default |
| NIC model | virtio-net, PCI `1AF4:1041`, "Red Hat VirtIO Ethernet Adapter" | No | The name comes from the signed NetKVM INF; the PCI IDs are what NetKVM binds to. Changing either breaks the driver | High |
| virtio-serial (agent channel) | `1AF4:1043`, "VirtIO Serial Driver", Red Hat; ports `app.seemless.agent.0`, `app.seemless.bulk.0` | No | Same driver binding; the port names are the agent's contract (docs/06) | High |
| GPU | virtio-gpu `1AF4:1050`, viogpu3d "Neptune"/UTM driver name | No | Driver binding; virtio-gpu code is off limits for patches (CLAUDE.md) | High |
| Monitor EDID | `RHT` / `QEMU Monitor` from `hw/display/edid-generate.c`, passed by virtio-gpu (no property for the name) | No | Would need a patch in virtio-gpu's EDID path (off limits). Whether viogpu3d gives Windows the EDID at all: "Guest check" | — |
| USB controller | qemu-xhci `1B36:000D` | No | Inbox driver binds by class; IDs need a patch | Low, not worth a patch |
| USB keyboard / tablet / storage / audio | Vendor `0627`/`46F4`, strings `QEMU USB Keyboard`, `QEMU USB Tablet`, `QEMU QEMU USB HARDDRIVE`, `QEMU USB Audio` | No | Hardcoded USB descriptors; a patch in hw/usb could change them. Windows' default names are generic ("HID Keyboard Device"), the strings show in device details | Low; left for a follow-up if wanted |
| TPM | swtpm: manufacturer `IBM`, vendor strings `SW  TPM` | No | libtpms constants; a libtpms patch | Medium: BitLocker/Windows Hello keys are bound to the TPM; changing its identity on an existing VM is risky |
| CD/USB media label of our tools disc | `SEEMLESS_TOOLS` | No | Only attached while tools are installed or updated; the agent finds it by label | — |

### Our own guest software

| Signal | Value | Changed? | Notes |
|--------|-------|----------|-------|
| Service | `seemless-agent-svc`, display name "Seemless Agent" (`guest/tools/agent/install.cmd`) | No | Renaming would touch the installer, updater and every host-side lookup. A developer who wants a clean machine can uninstall the guest tools (Zen, programs, notifications stop working) |
| Registry | `HKLM\SOFTWARE\Seemless\Agent` | No | Same |
| Files | `C:\Program Files\Seemless\…` | No | Same |
| Session agent process | `seemless-agent.exe`, elevated (D16) | No | Same |
| Setup traces | `firstboot.cmd` power settings (D15), unattend account | No | Normal Windows settings, not VM-specific |

### CPU, hypervisor and timing

| Signal | Value | Changed? | Notes |
|--------|-------|----------|-------|
| CPU identity | `-cpu host`: Apple's MIDR (implementer `0x61`), Windows names it from SMBIOS type 4 (now the real chip name) | Partly (name only) | The MIDR is the real CPU; an Apple CPU in a Windows PC is itself unusual. Not changeable under HVF |
| Hypervisor present (`Win32_ComputerSystem.HypervisorPresent`, systeminfo "A hypervisor has been detected") | True (also Task Manager's "Virtual machine: Yes", "Virtual processors"); FADT Hypervisor Vendor Identity `QEMU` | **Yes**, with `patches/qemu/0005` | On arm64 there is no CPUID hypervisor bit. Windows reads the FADT's Hypervisor Vendor Identity (ACPI 6.0+, offset 268), which QEMU hardcodes to `QEMU`; empty, Windows reports False with PSCI still over HVC (FADT ARM boot flags `0x0003`). Patch 0005: `virt,x-hypervisor-vendor-id=` | None seen; no Hyper-V enlightenments are used on `virt` either way |
| `virt` machine model | GICv3, PL031 RTC, PL061 GPIO, fw_cfg, virtio-mmio slots in the DSDT | No | Inherent; real ARM laptops use vendor ACPI tables and different devices |
| Timing | vCPU exits under HVF are slow; generic timer is the host's | No | Not changeable; timing-based checks will see a VM |
| Device set | No battery, no embedded controller, no sensors, no camera, no Wi-Fi/Bluetooth | No | Adding fake devices would mislead the software being tested |

## Design notes

- **Always on, no setting** (D21). `VMConfig.hardwareIdentity` holds only
  the seed (random at create; `effectiveSeed` derives one from the MAC for
  older VMs). The decoder reads only `seed`, so the 2026-12-14 keys in old
  configs are dropped at the next save.
- **Validation:** the seed is 32 lowercase hex digits. Host strings that are
  missing or not 1–64 printable ASCII fall back (table above). QEMU option
  values double their commas (`Mac15,3` → `Mac15,,3`).
- **Why files for types 0 and 3:** QEMU hardcodes the chassis type ("Other")
  and the BIOS "virtual machine" bit. A file for a type makes QEMU skip its
  own table of that type (`smbios_have_binfile_bitmap`); handles match QEMU's
  (`0x0000`, `0x0300`, which type 2 points at). `VMProcess` writes them into
  the run directory (`QEMUCommand.supportFiles`).
- **Why a patch for the disk only:** the disk's model is the most visible
  string left (Device Manager, Disk Management, `Get-PhysicalDisk`) and no
  QEMU option sets it; switching the boot disk to another controller would
  break boot. Patch 0004 adds two optional properties; unset, the device is
  byte-for-byte what it was.
- **No environment variables (D17):** config, app setting and `vm set` only.

## Guest check (2026-12-19, this Mac)

Owner's 'Windows 11' (Windows 11 build 26300, agent 0.0.29, until now the
Contoso laptop identity) on this Mac (MacBook Pro 14-inch Nov 2023, M3,
`Mac15,3`). Disk snapshot `pre-mac-identity` plus copies of `efi_vars.fd`,
`tpm/` and `config.json` first; the VM was left on the Mac identity (owner's
decision) and shut down through the agent afterwards.

```
seemlessctl disk snapshot --name "Windows 11" create pre-mac-identity
seemlessctl vm probe-identity --name "Windows 11" --out probe-mac.txt
seemlessctl vm run --name "Windows 11" --headless
seemlessctl agent launch --name "Windows 11" --path '…\powershell.exe' --arg=-NoProfile --arg=-Command --arg 'Get-CimInstance Win32_ComputerSystem | …' --wait process
seemlessctl vm stop --name "Windows 11"
```

Windows booted normally and the agent answered 20 s after start; the seed
was kept, so the serials and UUID are the ones the Contoso identity had.

| Query | Contoso (before) | This Mac (after) |
|-------|------------------|------------------|
| `Win32_ComputerSystem` Manufacturer / Model | `Contoso` / `Contoso Book 14` | `Apple Inc.` / `MacBook Pro (14-inch, Nov 2023)` |
| SystemFamily / SystemSKUNumber | `Contoso Book` / `CB14-A1` | `MacBook Pro` / `Mac15,3` |
| NumberOfLogicalProcessors / TotalPhysicalMemory | 6 / 8 GiB | 6 / 8581611520 (the VM's, unchanged) |
| `HypervisorPresent` | False | False |
| `Win32_ComputerSystemProduct` serial / UUID | `YSSTHXCXPX` / `3FE337F1-…` | same (seeded) |
| `Win32_BIOS` Manufacturer / SMBIOSBIOSVersion | `Contoso` / `1.4.2` | `Apple Inc.` / `mBoot-20457.80.49.0.1` |
| `Win32_BIOS` ReleaseDate | 9/18/2026 | empty in the probe run (systeminfo: 1/1/1601), then `12/3/2026 7:00:00 PM` (12/04/2026 shown in local time) after adding the macOS build date |
| `Win32_BIOS.BIOSVersion` | `CONTOS - 1, …` | `APPLE  - 1, mBoot-20457.80.49.0.1, EDK II - 10000` |
| `Win32_BaseBoard` | `Contoso`, `CB14-MB`, `A01` | `Apple Inc.`, `J504`, `Mac15,3` |
| `Win32_SystemEnclosure` ChassisTypes | `{10}` | `{10}` (Notebook) |
| `Win32_Processor` Name / Manufacturer / cores | `Apple M3` / `Apple` / 6 | same |
| `Win32_Processor.MaxClockSpeed`, systeminfo | 1000, "~1000 Mhz" | **still 1000**: Windows on arm64 ignores SMBIOS type 4's speeds |
| `Win32_PhysicalMemory` | `Contoso`, `LPDDR5 0` | `Micron`, `LPDDR5 0` |
| System disk (`Win32_DiskDrive`) model / firmware / serial | `Contoso NVMe SSD`, `41A0` | `APPLE SSD`, `591.40.3`, same seeded serial (`Get-PhysicalDisk` still showed FirmwareVersion `1.0`, its own cached value) |
| ACPI table headers | `CONTOS` / `CB14A1` | `APPLE ` / `MAC153  `, creator `BXPC` |
| systeminfo System Manufacturer / Model | `Contoso` / `Contoso Book 14` | `Apple Inc.` / `MacBook Pro (14-inch, Nov 2023)` |
| Lines naming a VM (probe summary) | — | 38 |

**Still visible (unchanged by this work):** the monitor now shows as
"Generic Monitor (QEMU Monitor)" (`DISPLAY\RHT1234`): the EDID does reach
Windows now, unlike on wp42, but it comes from virtio-gpu, which we do not
patch. Virtio NIC/serial/GPU drivers (Red Hat, Turing Software), ACPI
creator `BXPC`, `ACPI\QEMU0002`, BGRT `INTEL`/`EDK2`, `EDK II - 10000`,
the probe's own USB disk, our agent service and the computer name
`SEEMLESS`. CPU clock as above.

## Guest check (2026-12-14, historical: Contoso profile)

wp42 (Windows 11 build 26300, agent installed), 2026-12-14. A disk snapshot
`pre-identity` plus copies of `efi_vars.fd` and `tpm/` were taken first, and
afterwards the option was switched off and the snapshot and UEFI variables
put back, so wp42 is as it was. Both runs used a private QEMU build with
0004 (`build/vmid/prefix`); during the session another session's
`build-deps.sh --force qemu` also put 0004 into `build/prefix`.

```
seemlessctl vm probe-identity --root build/wp42/root --name wp42 --prefix build/vmid/prefix --out probe-before.txt
seemlessctl vm set --root build/wp42/root --name wp42 --physical-pc on
seemlessctl vm probe-identity … --out probe-after.txt
```

The first "after" boot timed out: Windows was still setting up the "new"
hardware (a PowerShell window had focus when the screen settled), so the
typed line was lost. The second boot ran normally: the disk's new identity
needs one boot to settle, and Windows booted from it without trouble.

| Query | Before (QEMU) | After (physical PC, laptop) |
|-------|---------------|-----------------------------|
| `Win32_ComputerSystem` Manufacturer / Model | `QEMU` / `QEMU Virtual Machine` | `Contoso` / `Contoso Book 14` |
| SystemFamily / SystemSKUNumber | empty | `Contoso Book` / `CB14-A1` |
| `Win32_ComputerSystemProduct` serial / UUID | empty / `00000000-0000-0000-0000-000000000000` | `W6X88KLTKQ` / `1DB000C9-04BF-4803-A513-CCA6FD6B5B25` |
| `Win32_BIOS` Manufacturer, version, date | `EFI Development Kit II / OVMF`, `0.0.0`, 2/6/2015 | `Contoso`, `1.4.2`, 9/18/2026 |
| `Win32_BIOS` Version (ACPI OEM + revision) | `BOCHS  - 1` | `CONTOS - 1` |
| `Win32_BaseBoard` | none (QEMU builds no type 2) | `Contoso`, `CB14-MB`, `A01`, `W0GTZ8LG7TZ9EE1` |
| `Win32_SystemEnclosure` | `QEMU`, ChassisTypes `{1}` (Other) | `Contoso`, `{10}` (Notebook), serial `W6X88KLTKQ` |
| Raw SMBIOS type 0 "VM" bit | `0x1C` (**set**, by edk2's own type 0) | `0x0D` (clear) |
| `Win32_Processor` Name / Manufacturer | `virt-10.0` / `QEMU` | `Apple M3` / `Apple` (the host chip) |
| Processor devices (PnP) | `ACPI\QEMU_-_ARMV8_(64-BIT)_…` named `virt-10.0` | named `Apple M3` |
| `Win32_PhysicalMemory` | `QEMU`, `DIMM 0` | `Contoso`, `LPDDR5 0` |
| System disk (`Win32_DiskDrive`, `Get-PhysicalDisk`) | `QEMU NVMe Ctrl`, serial `seemless0`, firmware `10.0.12` | `Contoso NVMe SSD`, `B22404C8CEE0C2D3`, `41A0` |
| ACPI table headers (FACP, APIC, DSDT, MCFG, IORT, PPTT, GTDT, SPCR, DBG2, TPM2) | oem `BOCHS `, table `BXPC    `, creator `BXPC` | oem `CONTOS`, table `CB14A1  `, creator `BXPC` |
| systeminfo System Manufacturer / Model / BIOS | `QEMU` / `QEMU Virtual Machine` / `EFI Development Kit II / OVMF 0.0.0, 2/6/2015` | `Contoso` / `Contoso Book 14` / `Contoso 1.4.2, 9/18/2026` |
| `HypervisorPresent`, systeminfo "A hypervisor has been detected" | True | True in this run; **False** with patch 0005 (see "Hypervisor flag") |
| Lines naming a VM (`probe-identity` summary) | 62 | 31 |

### What still shows a VM (after)

- **Hypervisor present** in this run (before 0005):
  `Win32_ComputerSystem.HypervisorPresent = True` and systeminfo's
  Hyper-V line. Not from SMBIOS (the VM bit is clear and it stays True);
  it came from the FADT, fixed by 0005 (next section).
- **virtio devices and their signed drivers:** "Red Hat VirtIO Ethernet
  Adapter" (`PCI\VEN_1AF4&DEV_1000`), "VirtIO Serial Driver"
  (`VEN_1AF4&DEV_1003`), Manufacturer "Red Hat, Inc.". The graphics adapter
  did not show up in `Win32_VideoController` or as a Display-class PnP device
  in this unelevated query.
- **ACPI:** creator ID `BXPC` in every table, `ACPI\QEMU0002` (fw_cfg) in
  PnP, BGRT `INTEL`/`EDK2` (edk2's boot logo table), and `EDK II - 10000`
  in `Win32_BIOS.BIOSVersion` / `SystemBiosVersion` (the UEFI firmware
  vendor and revision).
- **USB:** `QEMU QEMU HARDDISK USB Device` here is the probe's own disk;
  keyboard/tablet/audio descriptors still say QEMU in device details.
- **Our tools:** service `SeemlessAgent` ("Seemless Agent"),
  `C:\Program Files\Seemless`; and the setup's defaults: computer name
  `SEEMLESS`, user `Seemless` (`SetupPayload`; rename in Windows if needed).
- **Monitor:** Windows sees "Generic Monitor"
  (`DISPLAY\DEFAULT_MONITOR`): no EDID reaches it, so there is no "QEMU
  Monitor" name to hide.
- **TPM:** "Trusted Platform Module 2.0" (`ACPI\MSFT0101`); the
  manufacturer (swtpm: `IBM`) needs an elevated query, which the probe does
  not do (`tpmtool`: "device is not ready for use" unelevated).
- **NIC MAC:** still `02:…` (locally administered) unless an OUI is set.
- CPU MIDR, the `virt` platform devices and timing (see "CPU, hypervisor
  and timing").

Not checked: Windows activation state after the change (wp42 was put back
from the snapshot).

### Hypervisor flag (patch 0005)

The owner's Task Manager showed "Virtual machine: Yes" with the option on.
Since the SMBIOS VM bit was already clear, the remaining sources on `virt`
were the FADT (Hypervisor Vendor Identity `QEMU`, PSCI over HVC) and the
missing EL2. A private QEMU with a `virt` property for the FADT field
(and, as a fallback, an SMC PSCI conduit, which was not needed and is not
in the patch) was tried on wp42 with the laptop identity on; the probe now
also prints the FADT's ARM boot flags and hypervisor vendor:

| Run | FADT hypervisor vendor | PSCI | `HypervisorPresent` | systeminfo |
|-----|------------------------|------|---------------------|------------|
| Before 0005 (identity on) | `QEMU` | HVC | True | "A hypervisor has been detected" |
| 0005, `x-hypervisor-vendor-id=` (wrapper) | empty | HVC | **False** | Hyper-V Requirements list ("VM Monitor Mode Extensions: No", "Virtualization Enabled In Firmware: No") |
| 0005 through kit's feature probe (no wrapper) | empty | HVC | **False** | Hyper-V Requirements list (same) |

Task Manager's field was not looked at by eye in the VM; it shows the same
kernel flag (`HypervisorPresent`). Windows booted normally both times, and
nothing in the probe changed besides these lines. wp42 was put back to the
`pre-identity` snapshot afterwards.

## Follow-ups (not done)

- ACPI creator ID and the fw_cfg `QEMU0002` HID: small QEMU patches in
  `hw/acpi`/`hw/arm/virt-acpi-build.c` if wanted.
- USB descriptor strings (keyboard, tablet, storage, audio): a small hw/usb
  patch.
- Our own firmware build (also needed to drop UTM's logo, docs/02) would set
  the firmware vendor string and BGRT.
- A per-VM choice of computer and user name at image build.
