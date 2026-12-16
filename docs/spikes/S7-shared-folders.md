# S7: Mac folders in the Windows guest (game folders for FineWine's Play)

2026-12-15, wp42 (Windows 11 ARM64 26300, agent 0.0.20), QEMU 10.0.12 from
`build/prefix`. Owner direction (2026-12-15): "the way the runner should work
is not needing to copy the game into the vm, but mount the game folder (from
macOS) and install the needed dependencies."

This is the S7 spike the roadmap planned ("virtiofs, 9p, loopback SMB"),
narrowed to what Play needs: one game folder, read-only, visible in Windows
as a normal local path while the game runs.

## 1. Result

**Recommendation: a "game disk".** Seemless builds a read-only virtual disk
from the game folder (filesystem metadata made up front, file data read
from the Mac files when the guest asks), serves it over NBD from a
Seemless process, and hot-plugs it into the VM over QMP. Windows sees a
local fixed disk with a drive letter. No guest driver, no Windows feature,
no system setting, no third-party code. The guest can only read blocks, so
no path or symlink trick can reach outside the folder.

The filesystem it is formatted with is an owner decision (§5): exFAT was
measured and works; FAT32 is simpler but caps files at 4 GiB.

## 2. Measurements (wp42)

Test folder: `big.pak` 1 GiB, `rand.pak` 256 MiB, `assets\` 2000 × 16 KiB
(random data). Guest tool `mntbench.exe` (LLVM-MinGW, run with `run-file`):
1 MiB unbuffered sequential read, 2000 unbuffered random 4 KiB reads,
2000 small files open + read + close. Channel and TCP: host → guest stream
of 512 MiB, then 2000 × (8-byte request, 4 KiB reply).

| Candidate | How measured | Sequential | Random 4 KiB p50 / p99 | Small files (cold → warm) | Windows sees |
|---|---|---|---|---|---|
| Disk image, exFAT, usb-storage | image file hot-plugged | 971 MB/s | 166 / 250 µs | 8.8 ms → 0.27 ms per file | `D:\`, exFAT, fixed (type 3), read-only volume |
| Same image over NBD (`qemu-storage-daemon`, Unix socket) | stands in for the game-disk server | 353–363 MB/s | 182 / 331 µs (warm 77 / 127) | 4.7 → 4.3 ms per file | same |
| Byte channel (`channel.v1`, vioserial) | ceiling for a Cloud Files / ProjFS / WinFsp provider | 125 MB/s | request + 4 KiB: 210 / 1498 µs | (provider not built) | — |
| slirp TCP (10.0.2.2) | ceiling for SMB over QEMU's user network | 142 MB/s | request + 4 KiB: 199 / 686 µs | (no SMB server run) | — |

- **Small files:** most of the cold cost is Windows Defender's real-time
  scan of each file on first open (on in wp42); it applies to every option,
  including C:. The NBD run's small-file numbers stayed slow when warm,
  unlike the image run: that wasn't settled.
- **NBD costs** about two thirds of sequential speed against a local image
  (one Unix-socket hop per request; 1 MiB reads split by usb-storage), and
  little for random reads. Our own server can do better (bigger requests,
  no extra copy).
- **usb-storage** is QEMU's only hot-plug path today (`qemu-xhci`; no spare
  PCIe root port). A `pcie-root-port` reserved at VM start would allow
  virtio-blk, which should be faster (not measured).

## 3. Candidates

| Candidate | Verdict | Why |
|---|---|---|
| **virtio-fs** | Out | This QEMU has no `vhost-user-fs` device (`-device help`), and virtiofsd is Linux-only. Windows would also need virtio-win's viofs plus WinFsp. |
| **9p** (`virtio-9p-pci`, `-virtfs`) | Out | QEMU has it, but Windows has no 9p client. |
| **vvfat** (QEMU folder as FAT disk) | Out | Refuses folders over 516 MB ("Directory does not fit in FAT32"), and its directory snapshot is QEMU's GPL code. |
| **SMB, QEMU `-netdev user,smb=`** | Not recommended | Needs Samba's `smbd` (GPL-3.0, large, separate process; not installed: `/usr/sbin/smbd` is Apple's own server, not Samba). Bounded by slirp at about 142 MB/s. Windows sees a network path (`DRIVE_REMOTE`), which some launchers, DRM and anti-cheat refuse. |
| **SMB, macOS File Sharing** | Not without the owner | A system setting, shares over the Mac's network unless restricted. Same network-path problem. |
| **Cloud Files API provider** (agent + channel) | Possible, second choice | Built in: `cldflt` running, `cldapi.dll` present, no driver to install. The game sits on C: as NTFS placeholders (a local NTFS path). But data is hydrated onto the guest disk (a lazy copy unless dehydrated after play), the channel caps it near 125 MB/s with 0.2–1.5 ms per request, and guest writes must be blocked by ACL. The most code of all options. |
| **ProjFS** | Out | Optional feature, not installed in wp42 (`prjflt` absent); enabling it changes Windows. Whole files hydrate on first read. |
| **WinFsp + own provider** | Not recommended | Third-party kernel driver (GPL-3.0 with a FLOSS exception, or commercial), a new guest driver, and still the channel's throughput. |
| **UDF disk** (open standard) | Unproven | `hdiutil makehybrid -udf` image over NBD: Windows mounted it neither as a 512-byte disk (RAW), nor as removable (size 0), nor with 2048-byte sectors, nor as a USB CD. Not pursued further. |
| **Game disk, exFAT** | **Recommended** | Measured above. Windows' own exFAT driver; local fixed disk; files over 4 GiB; read-only. |

## 4. Design sketch (not built)

- **Server:** a Seemless process (kit, MIT) per mounted game: walks the game
  folder once with `openat`/`O_NOFOLLOW` and builds the exFAT boot region,
  FAT, allocation bitmap, upcase table and directories in memory. Each file
  gets a contiguous cluster run; reads of data clusters are served from the
  Mac file at the matching offset. NBD over a 0600 Unix socket in
  `/tmp/seemless-<uid>/`, read-only export (writes refused).
- **What's exposed:** only the game folder. Symlinks are skipped unless they
  resolve inside the folder (then served as the file); devices, sockets and
  FIFOs are skipped. Names Windows can't take are skipped and logged. The
  guest speaks only block reads, so it cannot name a host path at all.
- **Lifetime:** see §4a.
  The folder must not change while mounted: Steam doesn't update a running
  game; a size change between scan and read returns zeros past the old end
  and is logged.
- **Path for the game:** the drive letter varies, so the runner reports it,
  or the agent mounts the volume at a fixed folder
  (`C:\Seemless\Games\<appid>`, a volume mount point) so the path is stable
  for Windows and the game.
- **Dependencies:** read from the mounted disk (`_CommonRedist`,
  `installscript.vdf`), installed by the service where they need
  administrator rights, recorded per VM, skipped next time. A separate step
  after the owner picks the mount.

## 4a. Unmount when the game ends (owner, 2026-12-15)

Owner: "when the game is quit (either forcefully or gracefully within the
game itself) the game should be unmounted from the VM". The game disk lives
exactly as long as the game's process tree.

**Measured on wp42 (2026-12-15):**
- **Pull while in use:** a PowerShell reader held `D:\big.pak` open and
  was reading it when the device was removed (`device_del`). QEMU removed
  the USB device and its block node (`blockdev-del`) at once, within 2 s.
  The reader got "The volume for a file has been externally altered so
  that the opened file is no longer valid" and exited 3. So the host never
  waits for the guest: an open handle can't keep the disk plugged.
- **Plug again:** the same image plugged right after came back as `D:`
  (label GAME) and read normally; nothing stale was left.
- **Windows restart in the same QEMU** (`vm restart`, QEMU pid unchanged):
  the disk was **still plugged** and still `D:` after the reboot. QEMU
  keeps hot-plugged devices across a reset, so Seemless must unplug on
  reset itself.

**Design (to build with the game disk):**

| How the game ends | What unplugs the disk |
|---|---|
| Normal exit, crash in the guest | The broker's launch ends when the process tree ends (`--wait tree`, the job object, so launcher → game is followed). It waits a grace of 5 s for children the job didn't catch, then unplugs. |
| `stop`, Force Shut Down (143/137), runner killed (SIGKILL: broker sees the connection drop), Steam or FineWine quit | The broker ends the launch as today (graceful, then forced after 10 s) and unplugs when the tree is gone or the force ran out. |
| Seemless quits | The broker unplugs every game disk before it lets go of the VM. |
| Windows restarts (QEMU stays) | The broker unplugs on QMP's `RESET` event, and again whenever the agent reconnects with a new epoch (belt and braces). |
| VM stops or QEMU crashes | The devices go with QEMU. The game-disk server exits when QEMU's process ends, and its socket is deleted with the VM's other sockets. Nothing is recorded in the VM, so nothing can come back at the next boot. |
| Leftovers | At every plug, any game disk without a live launch is unplugged first (as launch drives are). |

- **Open handles:** unplugging is a surprise removal for Windows. Programs
  still holding files get I/O errors; nothing can keep the disk busy or
  block the next plug. Seemless logs which launch still had processes
  when it unplugged.
- **Path:** a drive letter, not an NTFS mount point. A mount point would be
  a folder on C: that outlives the disk and the boot (a stale mount). If a
  fixed path is wanted later, the service must remove it at unplug and at
  every agent start.
- **Tests to add when built:** one per row above with stand-in programs on
  wp42 (normal exit, child that outlives its launcher, crash, `stop`,
  `stop --force`, runner SIGKILL, app quit, `vm restart`, `vm stop`, QEMU
  killed), each checking that the guest has no game volume afterwards and
  that the next plug works.

## 4b. Guest writes (owner chose "Allow writes", 2026-12-15)

The owner chose writes over read-only, knowing Windows can then change
files Steam verifies: guest writes become changes to the Mac files in the
game folder.

**Why not apply block writes to Mac files as they arrive.** The guest's exFAT
driver writes data clusters, FAT entries, the allocation bitmap and directory
entries separately, in its own order, with no journal. A cluster freed by a
delete can be reused by a new file before the delete's directory write
arrives. Mapping each data write straight onto "the Mac file that owned this
cluster" would then write the new file's bytes into the old file. If the VM
died at that moment the Mac folder would be wrong, and Steam's files with it.
So block writes are never applied to Mac files directly.

**Design: overlay as journal, commit at clean unmount (write-through per
session).**
1. **During play** every guest write goes to a per-game overlay in Seemless's
   storage (`<root>/game-disks/<id>/overlay`, 4 KiB blocks plus a block map).
   Reads return overlay blocks first, then the synthesised disk. The Mac
   folder isn't touched.
2. **At unmount** (game tree ended, or any exit path that leaves Windows
   running) the agent's service flushes and dismounts the volume
   (`FSCTL_LOCK_VOLUME`, `FSCTL_DISMOUNT_VOLUME`; forced if a handle stays
   open, logged). Then the disk is unplugged.
3. **Commit:** Seemless reads the disk as Windows left it (overlay over the
   synthesised image), checks the exFAT boot sector's VolumeDirty flag is
   clear and the metadata is well-formed (every check below), and compares
   it with the tree it built at mount. Result: a list of file operations.
   - unchanged file: nothing;
   - file data changed in place, same clusters and size: write the changed
     ranges into the Mac file;
   - file replaced, grown, shrunk or new: write the whole new content to a
     temporary file in the same Mac folder, `fsync`, `rename` over the old
     one (atomic per file);
   - renamed: found by the same first cluster, `rename`;
   - deleted: `unlink` (last, after every write);
   - new or deleted folders: `mkdir` before, `rmdir` after.
4. **Journal:** before the first Mac change, the operation list is written to
   `<root>/game-disks/<id>/commit.json` and `fsync`ed; each operation is
   marked done as it completes, and the overlay is kept until the commit
   finishes. If the Mac side dies mid-commit, the next start (or the next
   mount of that game, before anything else) finishes it from the journal:
   every operation can be repeated safely.
5. **If Windows didn't unmount cleanly** (VM killed, QEMU crashed, power
   lost, VolumeDirty set, or metadata fails a check): nothing is committed
   and the Mac folder stays exactly as it was. The writes are **not**
   discarded (parent, 2026-12-15): the overlay and the layout it was made
   against stay as that folder's pending session, the runner says so once
   (`"writes": "pending"`, one stderr line). The next `play` of the folder
   shows Windows the volume as that session left it (Windows repairs or
   reuses it), so the writes are applied at that run's clean unmount;
   `seemlessctl game-disk apply` applies them after the same checks, and
   `game-disk discard` drops them. Pending writes are used only while the
   Mac folder is as it was at that mount (sizes and modification times of
   every file); otherwise they stay pending, with the reason. They are
   deleted only when applied or discarded. Seemless never guesses at
   half-written metadata.

**Validation (the guest is untrusted):**
- Names: 1–255 UTF-16 units, valid UTF-16, no NUL, `/`, `:` or control
  characters, not `.` or `..`, no trailing dot or space, and valid UTF-8
  after NFC (what APFS stores). Case-insensitive duplicates in one folder:
  refused (APFS is usually case-insensitive).
- Paths: built only from validated names under the game folder's directory
  file descriptor (`openat`, `mkdirat`, `renameat`, `unlinkat` with
  `O_NOFOLLOW`); depth ≤ 64. Any existing Mac component that is a symlink
  or not a regular file/folder stops the commit (nothing applied).
- Metadata: every cluster chain within the volume, no cycles, no cluster in
  two files, sizes ≤ allocated clusters, entry-set checksums valid,
  directory sets well-formed. A failed check = unclean (point 5).
- Size: the volume's free space is the write quota (default: 4 GiB or 25 %
  of the game's size, whichever is larger, at most 64 GiB); the overlay
  can't grow past the volume. The commit also checks the Mac volume has
  room before it starts.
- Nothing from the guest becomes a symlink, hard link, extended attribute,
  ACL or permission bit on the Mac. New files are 0644, folders 0755,
  owned by the user.

**Not live:** while the game runs, its writes are only in the overlay. A Mac
program reading the folder during play sees the old files; Steam doesn't
(it doesn't touch a running game's folder). If live write-through is ever
wanted, it is a different design.

## 5. Owner decisions before building

**Answered 2026-12-15:** 1 exFAT; 2 writes allowed (design §4b); 3 the copy
step is removed from Play entirely (a game that can't be mounted gets an
error naming why; `run-file` and channels stay for fwsteam and the Steam
bridge); 4 dependencies as planned. The exFAT patent position for an
independent implementation has not been checked: Microsoft published the
specification in 2019 and pledged exFAT patents to the Open Invention
Network; that is not legal advice and not verified for Seemless
(THIRD_PARTY.md).

1. **Filesystem for the game disk.**
   - exFAT works and is measured. Its specification is public (Microsoft
     published it in 2019), but I have not checked its patent position for
     an independent implementation; that's yours to judge, or to have
     checked.
   - FAT32 is the simple, old format, but no file can exceed 4 GiB, and
     some games ship bigger packs.
   - NTFS would look most "normal" but is far more work.
2. **Read-only.** I recommend read-only, enforced on the host. Steam owns the
   folder and verifies it, and most games save in the user profile. Games
   that write into their own folder would fail.
3. **A fixed path vs a drive letter** (mount point needs the service; no
   owner decision unless you want one).
4. **Copy path.** Play stops copying once the game disk works. I'd keep
   `run-file` and channels (fwsteam's own install and the Steam bridge need
   them), and keep the copy only as a fallback for games the disk can't
   serve (e.g. FAT32 and a file over 4 GiB), or drop it.

## 6. Found on the way

- Agent 0.0.20's `PrepareChannel` failed once with error 433 ("A device which
  does not exist was specified") right after a hot-add: the port's name
  existed before its device had started. Fixed: the service now waits on
  433 as on not-found (`svc/src/win/channels.rs`, still 0.0.20, not
  re-measured in the guest).

## 7. Game disk build, first part (2026-12-15, WP6.9e)

Built in kit (`kit/Sources/SeemlessKit/GameDisk/`), uncommitted:
- `ExFATVolume`: walks the folder (no symlinks, names Windows can't take
  and case duplicates skipped and listed), lays out exFAT (32 KiB clusters,
  one contiguous run per file and folder, FAT and bitmap computed from the
  runs) and reads any byte range; file data comes from the Mac files.
  The boot code is HLT (`0xF4`): with zeros there Windows read bytes 446–509
  as an empty MBR and didn't mount the volume.
- `GameDiskServer`: NBD (fixed newstyle, simple replies; READ, WRITE, FLUSH,
  FUA) on a 0600 Unix socket; writes go to `GameDiskOverlay` (4 KiB blocks
  in a sparse file + a block list written at every flush).
- `ExFATReader` + `GameDiskCommit`: parses the volume the guest left
  (bounds, chain cycles, shared clusters, set checksums, names, depth,
  entry count; any failure = not clean), plans the file operations and
  applies them with a journal in the order of §4b. Windows' own
  `System Volume Information` and `$RECYCLE.BIN` at the root are never
  committed.
- `seemlessctl game-disk serve|commit` for experiments.

**Checked:**
- macOS's `fsck_exfat` passes on the generated volume and its exFAT driver
  reads every file byte for byte (`ExFATVolumeTests`), also through QEMU's
  NBD client (`qemu-img convert` of a 1.3 GB folder, 5.4 GiB volume).
- wp42: Windows mounts it as `D:` (exFAT, fixed, 4 GiB free). Reads:
  1 MiB sequential 268–270 MB/s, random 4 KiB p50 70–79 µs / p99 150–161
  µs, small files 4.3 ms cold (Defender) and 39 µs warm.
- wp42 writes (new folder and files, a 20 MB file, an in-place 16-byte
  patch in a 256 MiB file, rename, delete, rewrite): after unplugging
  without an explicit dismount, the volume was clean (VolumeDirty 0),
  `fsck_exfat` passed, and `game-disk commit` applied exactly those
  changes to a copy of the folder (the 20 MB file's SHA-256 matched; the
  big file differed in exactly the 16 patched bytes; the rename moved the
  file; no temporary files or journal left; nothing from System Volume
  Information).
- Host tests (`GameDiskCommitTests`): macOS as the writer (create, rename,
  delete file and folder, rewrite, in-place patch) commits exactly; a
  `..` name with a valid checksum is refused; a broken set checksum is
  "not clean"; a symlink planted in the Mac folder stops the commit with
  nothing written through it.

## 8. `play` built (2026-12-15, WP6.9e, agent 0.0.21)

Runner `play` (contract §2A.11), broker and both backends (app,
`seemlessctl finewine broker`), `GameDiskSession`/`GamePlay` in kit, agent
`MountGameDisk`/`UnmountGameDisk` (docs/06 "Service: game disks"),
`seemlessctl game-disk pending|apply|discard`. Per-folder state in
`<root>/game-disks/<key>/` with a flock per folder and per guest folder.
Pending writes are carried by rebuilding the same volume (same serial,
same layout) while the folder's fingerprint (every path, size, mtime) is
unchanged; that replaces the "layout saved at mount" of §4b.

**Exit paths on wp42** (stand-in game: `cmd.exe` writing in `{game}`;
CLI broker, not the app):

| Exit path | Runner | Writes | Mac folder | Guest after |
|---|---|---|---|---|
| Normal exit (code 3) | 3 | saved | save file there | no mount point, no drive letter, no record |
| `stop --force` | 137 | saved | yes | clean |
| `stop` (graceful) | 143 | none | – | clean |
| Runner SIGKILL | (killed) | saved by the broker | yes | clean |
| Second play of the folder | 126 `… already in use by another play` | – | – | – |
| Child outlives its launcher (`--wait tree`) | waits for the child; its file saved | saved | yes | clean |
| Hard reset (`vm restart`) | 125 `agent restarted` | saved (Windows had flushed; volume clean) | yes | stale mount point removed at the next service start |
| `vm stop` (guest shutdown) | 125 | saved | yes | – |
| QEMU killed while writing | 125 + `seemless: game writes not saved yet: …` | pending | unchanged | next `play`: stale mount point replaced, `chkdsk` repaired the dirty volume in 0.5 s, the 644 files written before the kill + the new one saved, every file's content checked |

Found and fixed on the way: (1) a disk plugged within about a second of
the previous unplug was missed by Windows (4 of 4 at 0 s, 0 of 4 at
1–5 s): the host now waits 3 s after an unplug, and each disk has its own
USB serial; 8 back-to-back plays then took 3–4 s each. (2) After a QEMU
kill the registry record of the mount point was lost (not yet flushed):
the service flushes it before mounting, and a stale volume mount point at
the target folder is removed at mount. (3) Windows doesn't clear an exFAT
dirty mark by itself: the service runs `chkdsk /f /x` on a dirty game
disk before mounting it.

**`--deps auto` (built 2026-12-15):** on wp42 a stand-in game with
`_CommonRedist\vcredist\2019` and `_CommonRedist\DirectX\Jun2010`
(Steam-format install scripts, a stand-in installer that logs its user and
command line) installed both as `SYSTEM` with Steam's arguments
(`/q /norestart`, `/silent`) in 10 s with the play; the next play said
`already installed` for both (5 s). An installer exiting 1603 gave 126
`dependency Broken: fail.exe exited 1603 (0x00000643)` and left no mount;
`--deps none` skipped it.

**Through the app (2026-12-15):** the bundled runner started Seemless and
the stopped VM and played (exit 6, writes saved, 19 s). Seemless killed
(-9) mid-game: the runner gives 125 with `writes: pending` ("Seemless
stopped before the game disk was unmounted"), `game-disk pending` shows the
folder `interrupted`, and the next play saved the writes made before the
kill. A VM left running by a Seemless that died can't be used by a new
Seemless (the existing ownership rule) and the runner only says so after
5 minutes; stop the VM first.

**Seemless quit mid-game (2026-12-15):** quit as ⌘Q does, the quit alert
answered "Shut Down and Quit" by the debug launch argument `--quit-after`
(no click possible on this Mac). The app asked the game to end (a console
program without a window: forced after the 10 s grace, the runner gives
137 `terminated`), unmounted the game disk and saved its writes (`writes:
saved`, also the pending ones of an earlier interrupted session), shut
wp42 down and exited, 19 s after the alert. `game-disk pending` was empty.

**FineWine's stand-in through `play` (FineWine's session, 2026-12-15):**
cold start to unmount in about 21 s on wp42, no dependencies declared,
38 Steam calls with 0 refused; only the stand-in's own `C:\SteamLibrary`
layout check failed, as expected (the game is at `--mount-at` now).

**Not checked:** real Steam/games and real redistributables (the owner's
to try).
Nothing was checked by eye.
