# FineWine runner: a Seemless VM as a prefix's runner (design)

Date: 2026-12-14. Status: **design; owner decisions recorded (§3); contract v1 pinned (§2A). No product code,
and no probe run.** Owner request (2026-12-14): *"I'd like this to be able to
integrate with FineWine as a runner. (this is only registered with FineWine,
it wont be known by Steam). For a given prefix, the VM can be chosen as the
runner."*

Evidence: FineWine's source at `~/Github/Endfield_FineWine` (commit
`75e5513`, read only), the installed `/Applications/FineWine.app` (0.1.0) and
the owner's FineWine data folder (read only; nothing changed, no FineWine
process started). Citations below are `FW:<path>:<line>` into that checkout.
Tags: **[seen]** in source or on disk; **[inferred]** needs the check named.

## 1. Findings: how FineWine works today

### 1.1 Prefixes

- A prefix is a folder, which is also the `WINEPREFIX`, holding
  `finewine.json` (`PrefixMetadata`) beside Wine's `drive_c`, `dosdevices`
  and `*.reg` [seen: `FW:finewine-app/Sources/FineWineCore/Prefix.swift:55`,
  `:124`; on disk `~/Library/Application Support/FineWine/Prefixes/REKA-a0cdcf78`].
- The **runner choice is one field per prefix**:
  `PrefixMetadata.runtimeID` (e.g. `finewine-12.0-rc1-1`) [seen:
  `Prefix.swift:58`; both real prefixes have it]. A missing or unknown id
  falls back to the built-in runtime
  (`FW:…/Runtime.swift:200`).
- A program is `Program { name, windowsPath ("C:\…\Game.exe"), arguments[],
  workingDirectory, environment[], shortcutPath, iconPath }`
  (`Prefix.swift:4–25`). Programs come from the installer's shortcuts
  (`ProgramScanner`, `PrefixService.importDiscoveredPrograms`,
  `FW:…/PrefixService.swift:385`) or are added by hand.
- Prefixes live under `~/Library/Application Support/FineWine/Prefixes`, on
  external drives, or custom folders (`FW:…/Paths.swift`, `PrefixDrives.swift`).
  `FINEWINE_HOME` moves FineWine's whole data root (`Paths.swift:17`), which
  is FineWine's own test hook (a Seemless tool must not depend on it, D17).

### 1.2 Runtimes ("runners") and registration

- A runtime is a **Wine build** plus `runtime.json` (`RuntimeManifest`,
  format 2). Full spec: `FW:docs/finewine-runtime-format.md`. Kinds:
  `managed` (copied into `…/FineWine/Runtimes/<id>`), `bundled` (inside the
  app), `external` (a folder the user pointed at, listed in
  `external-runtimes.json`) (`Runtime.swift:207–216`).
- A **description-only** runtime is allowed: a folder with just
  `runtime.json` whose `root` names a build elsewhere. That is how a
  third party registers today, by dropping a folder into `Runtimes/` or by
  Settings ▸ Wine Runtimes ▸ Add Runtime… [seen: format doc "Two ways"].
- **But the contract is Wine's.** `problems()` refuses a runtime without an
  executable loader and wineserver and a `lib/wine` folder
  (`Runtime.swift:360–396`). The format's own limits section says a
  description "cannot run a script of its own before or after a program, and
  it cannot change how FineWine lays a prefix out".
- There is **no plugin, runner API, CLI or XPC service**. The only external
  entry point is the URL scheme `finewine://launch?prefix=&program=` and
  `finewine://show?prefix=&section=` (`LaunchURL.swift`;
  `CFBundleURLSchemes = finewine` in the installed Info.plist).

### 1.3 Launching a program

`PrefixService.launch(programID:)` (`PrefixService.swift:590`) →
`LaunchPlanner.plan(for:)` (`LaunchPlan.swift:676`):

- **Exe:** the runtime's loader (`bin/wine`). **Arguments:**
  `[program.windowsPath] + gameFixes + program.arguments`.
- **Working directory:** the program's Windows working folder mapped to the
  Mac through `dosdevices` (`WindowsPath.macURL`), else the prefix folder.
- **Environment:** only `PATH HOME USER LOGNAME TMPDIR LANG LC_ALL SHELL`
  are inherited (`LaunchPlan.swift:97`), then `WINEPREFIX`, `WINESERVER`,
  `DYLD_FALLBACK_LIBRARY_PATH`, `WINEDLLOVERRIDES`, `WINEDEBUG`, the
  description's `environment`, the prefix's settings and the program's own
  variables, plus `FINEWINE_*` switches.
- **Before starting** it checks the exe exists **on the Mac** inside the
  prefix (`PrefixService.swift:594–597`), writes registry settings into the
  prefix's `.reg` files (`applySettings`, `:187`), extracts the icon from the
  PE file, may start a warm wineserver, and syncs GLDirect files.
- **drive_c mapping:** `C:` = `<prefix>/drive_c`, other letters via
  `dosdevices/<x>:`, `Z:` = the whole Mac filesystem (`WindowsPath.swift`).
- Mac files outside a prefix (installers): `wine /mac/path/setup.exe` or
  `wine msiexec /i /mac/path/x.msi`, cwd = the file's folder
  (`LaunchPlan.swift:757`).

### 1.4 Running, exit, stop, logs, shortcuts

- `SystemProcessRunner.start` (`ProcessRunner.swift`) starts the loader with
  stdin null, **stdout+stderr into one log file** (FineWine's notes first),
  QoS user-interactive, and calls `onExit(terminationStatus)`. The app keeps
  `running[prefix.id]` from those pids (`FW:finewine-app/Sources/FineWine/AppModel.swift:308`, `:1039`).
- **"Is anything running"** also comes from processes holding
  `<prefix>/.finewine-alive` open (`lsof`) or showing
  `WINEPREFIX=<prefix>` in `ps -E` (`PrefixProcesses.swift:38`). Program
  names come from `ps` command lines, which Wine rewrites to the Windows
  command line (`RunningPrograms.swift`).
- **Stop:** Shut Down = `wine wineboot --shutdown`; Force = `wineserver -k`
  then kill what is left (`PrefixService.swift:269–292`). Quit asks running
  programs to close, then forces after 5 s (`closeEverything`).
- **Logs:** one file per launch under `…/FineWine/Logs` (`logFile(for:)`),
  collected by "Collect Logs…".
- **Shortcuts:** `~/Applications/FineWine/<Program>.app`, a script running
  `open 'finewine://launch?…'` (`ShortcutApp.swift`). Icons are extracted
  from the exe's PE resources inside the prefix.
- **Install/uninstall** of programs: run the installer in the prefix, then
  scan its shortcuts; Remove only drops the program from the list.
  Uninstall is Wine's `uninstaller` tool.

### 1.5 Steam

- FineWine's Steam tool (`finewine-proton` in Mac Steam's
  `compatibilitytools.d`) makes one prefix per game and **only uses a runtime
  with the Steam bridge**: `steamRuntime()` takes the first usable runtime
  whose `steamBridge != nil` (`SteamPlay.swift:579–581`), and a Steam run on
  a runtime without one is refused (`:779`). A VM runner has no bridge, so
  Steam never reaches it unless FineWine is changed to allow it [seen].
- Owner decision 2026-12-15 (Q10, §3): a Steam game's prefix (`steamAppID`
  set) **may choose the VM runner** in FineWine's runtime picker, like any
  prefix. The runner is never in Mac Steam's compatibility tool list, and
  `steamRuntime()` never returns it. Since Q11 (2026-12-15), a Steam run of a game whose
  prefix is on the runner goes through S9 shape B (FineWine's VM bridge over
  a `channel.v1` byte channel, §2A.9). It is refused with a message, before
  anything is changed, when the runner lacks `channel.v1` or the game has
  not been copied into the guest. The prefix's Wine side (`drive_c`,
  registry, its Wine program list, `steamAppID`) is kept, so choosing Wine
  again restores it exactly (FineWine's `docs/finewine-runtime-format.md`,
  "A Steam prefix on a runner").

### 1.5b Relation to S9 (Steam pseudo-prefix)

S9 (`docs/spikes/S9-steam-in-vm.md`, owner decisions 2026-11-24) studied the
VM as a **pseudo-prefix that FineWine's Steam tool** (`finewine-proton`)
picks per game, with a cross-VM `lsteamclient` bridge to Mac Steam (shape B).
This design is the **non-Steam half of that idea and does not depend on
it**: the same "VM as a prefix" mapping, launch with an exit event, and the
agent's `process.v1`, but entered from FineWine's own UI and shortcut apps,
never from Steam. Nothing here touches `compatibilitytools.d`, the Steam
bridge or `finewine-proton`. FineWine's Steam tool never makes a VM-runner
prefix (it requires a runtime with the bridge, §1.5). Since 2026-12-15 (Q10)
an existing Steam prefix may choose the VM runner in FineWine, and its programs
then come from the VM. Since Q11 (2026-12-15) S9's Steam-in-VM path is built on
this runner instead of on `seemlessctl steam-run`:
- Seemless adds only the generic byte channel (§2A.9).
- FineWine starts its own Mac proxy and guest helper, through `channel` and
  `launch`.
- `steam-run` and S9's `seemless.steam` port are not built.

### 1.6 Licence

FineWine's repository is **GPL-3.0** (`FW:LICENSE`). Seemless is MIT
(`LICENSE`). FineWine's runtime bundles further licences (Wine LGPL, FEX MIT,
…) that do not matter here because Seemless uses none of it.

### 1.7 What this means

FineWine cannot use a Seemless VM through its current runtime format
without impersonating Wine. A fake `bin/wine` + `bin/wineserver` +
empty `lib/wine` would pass `problems()`, but then:

- launch fails before the loader runs, because the exe must exist in the
  prefix's `drive_c` (`PrefixService.swift:594`);
- the loader would have to read `WINEPREFIX` from its environment to know
  the prefix, which D17 forbids for Seemless code;
- `wineboot --init`, registry writes, `regedit /S`, `wineserver -k` and
  every `FINEWINE_*` setting would be meaningless or have to be faked;
- program discovery reads Wine's shortcut files in `drive_c`, and icons are
  read from PE files there.

So the design needs a **small, explicit runner contract in FineWine**
(FineWine work, GPL, in its own repo) and a **runner executable in Seemless**
that implements it. The owner maintains both projects, so this is a choice
of where code lives, not a negotiation.

## 2. Design

### 2.1 Shape

```
FineWine (GPL)                      Seemless (MIT)
──────────────                      ──────────────────────────────────────
prefix, runtimeID = "seemless" ─┐
  runnerTarget = "Windows 11"    │  exec, typed argv, JSON on stdout
                                 └─► seemless-finewine-runner  (in Seemless.app)
                                        │ Unix socket, per-user, 0600
                                        ▼
                                     Seemless.app  "runner broker"
                                        │ boots/resumes VM exported, Zen
                                        ▼ agent link (one client: the app)
                                     svc ─► session agent: LaunchProcess
                                        ▼
                                     program runs in Windows, shown as its
                                     own Mac app (per-app host, D14)
```

- **One process per launch.** FineWine starts the runner like it starts
  `wine`; the runner lives exactly as long as the guest program (or its
  process tree), then exits with its code. FineWine's pid tracking, log file
  and `onExit` keep working unchanged.
- **The app is the only agent client.** The agent channel serves one client
  (docs/05 "Programs view"), Zen already holds it, and the program has to be
  shown in Zen anyway. So the runner never talks to the VM; it talks to
  Seemless.app, starting it if needed. This mirrors the per-app host relays
  (D14).
- Communication is exec + argv + JSON + a socket: arm's-length, no linking
  either way (§2.8).

### 2.2 FineWine side: runner runtimes (format 3)

FineWine work in its own repo, under its GPL-3.0, built **in parallel** with
the Seemless side (owner, Q1). The exact formats are pinned in **§2A**; this
section says what FineWine does with them.

- **Registration:** a runtime folder holding a format 3 `runtime.json` with
  `"kind": "runner"` (§2A.1). FineWine's checks for that kind replace the
  Wine ones (no `lib/wine`, no wineserver) and run `runner hello`.
- **Per prefix:** `runtimeID` names the runner runtime and the new
  `runnerTarget` names the VM (§2A.2), chosen in Configuration ▸ General ▸
  Runtime from `runner targets`. All Wine settings are greyed out for a
  runner prefix (capabilities `[]` already does most of this). Registry
  writes, wineboot, warm server, GLDirect, emulator refresh, game fixes and
  dialog answerer are skipped for `kind: runner`.
- **Launch:** FineWine skips the `drive_c` existence check and runs
  `runner launch` (§2A.4) instead of `wine`, with its usual `ProcessRunner`:
  pid, log file, `onExit`. Programs' own variables are dropped with a log
  note (owner, Q6).
- **Programs:** "Find installed programs" runs `runner programs` instead of
  scanning `drive_c`; new programs get `runnerKey`.
- **Installers, tools, stop:** `runner run-file`, `runner tool`,
  `runner stop [--force]`.
- **Steam:** unchanged code already refuses (no `steamBridge`), and
  `finewine-proton` never offers runner runtimes. Since 2026-12-15 (Q10) the
  runtime picker offers them for a prefix with `steamAppID` too; such a
  prefix keeps its Wine programs aside (`parkedPrograms`, FineWine-only, not
  part of the contract) and gets them back on Wine, and FineWine refuses
  Steam starts of its game while the runner is chosen. Nothing is written to
  Steam's `compatibilitytools.d` by Seemless or FineWine.
- Shortcut apps keep working: they open `finewine://launch`, FineWine runs
  the runner.

### 2.3 Seemless side: the runner executable

`seemless-finewine-runner`, a small Swift CLI target in `kit/` (logic in
`SeemlessKit/FineWine/`, tested), copied into
`Seemless.app/Contents/Helpers/` by `build-app.sh` and the release bundler,
signed like the other helpers. No UI, no Dock icon (plain Mach-O, not a
bundle).

It implements contract v1 exactly as pinned in **§2A**: commands, JSON,
exit codes, result file and signals.

**Where the runner finds Seemless:** it is inside the bundle, so it uses
that app (`Bundle` of its parent) and the app's storage root from Seemless's
own preferences (`AppPreferences`), never environment variables.
`--root <dir>` is the typed override for tests (D17).

### 2.4 Prefix ↔ VM: where the files are and what drive_c means

The owner's sentence: *for a given prefix, the VM can be chosen as the
runner.* Three readings were considered:

| Option | What runs | Pros | Cons |
|---|---|---|---|
| **A. Install in the guest** (recommended) | Programs are installed into the VM's own `C:`; the prefix is FineWine's list, settings and logs for them | Real Windows: registry, services, drivers, anti-cheat, installers all behave; no shared-folder dependency; fast disk | The prefix's own `drive_c` is unused; programs already in a Wine prefix must be reinstalled (or moved, below) |
| B. Prefix shared into the guest | The prefix's `drive_c` mounted as e.g. `P:` (S7 shared folders); the exe runs from there | Same files as the Wine prefix; switch runner back and forth | Programs miss their registry, services and installed runtimes (only portable games work); S7 not done; virtiofs/9p/SMB speed for game assets unknown; Windows writes into a Wine prefix |
| C. Copy into the guest | Copy `drive_c\Program Files\Game` in once | Works without S7 | Duplicates tens of GB; same registry gap as B |

**Recommendation: A for v1, B as an opt-in later** for portable games once
S7 lands. Under A:

- **`drive_c` of a runner prefix is not Windows' C:.** FineWine's "Show
  C: drive" and Game Files for a runner prefix are hidden in v1 (later: the
  guest's C: through the S7 share, read-only).
- **Many prefixes may name the same VM.** VMs are large (tens of GB), so a
  prefix is a *view* of programs in that VM: two prefixes on 'Windows 11'
  share one Windows, and FineWine says so in the picker ("shared with
  2 other prefixes"). A per-prefix copy-on-write overlay of a golden image
  (docs/02) is the later answer if isolation is wanted (Q2).
- **A program's identity in a runner prefix** is the guest's: either an
  `app_key` from `ListApps` (Start-menu shortcut or AUMID, as the Programs
  grid uses) or an absolute guest path (`C:\Games\X\X.exe`). FineWine's
  `Program.windowsPath` holds the path; a new `Program.runnerKey` holds the
  app_key when there is one; launch prefers the key.
- **Installers from the Mac** (`run-file`): v1 reuses the existing
  "Open in Seemless" route (`VMManager.launch`: read-only `SLRUN` USB drive,
  docs/07), but started by the new `LaunchProcess` on the drive's file so
  the exit code comes back (the logon-task launcher has no exit). With S7
  it becomes a path on the share.

### 2.5 Wine tools in a VM prefix

| FineWine tool | In the VM |
|---|---|
| Wine Configuration | opens Seemless's VM Settings window for the target (the broker shows it; nothing runs in the guest) |
| Registry Editor, Control Panel, Task Manager, Command Prompt, Notepad, File Manager | `regedit.exe`, `control.exe`, `taskmgr.exe`, `cmd.exe`, `notepad.exe`, `explorer.exe` by fixed name (System32 only) |
| Add or Remove Programs | `ms-settings:appsfeatures` through Explorer |
| Restart Windows / Update prefix | hidden for runner prefixes (not in contract v1) |

### 2.6 Lifecycle

1. FineWine runs `runner launch`. The runner connects to
   `/tmp/seemless-<uid>/runner.sock` (socket paths must stay under
   104 bytes; dir 0700, socket 0600, peer uid checked with `getpeereid`).
   No socket → it starts Seemless.app through LaunchServices with the typed
   launch argument `--runner-broker` (its main window opens behind other
   apps, not brought forward) and retries
   for 30 s.
2. The broker resolves the VM: stopped → start it exported (the app's normal
   start: agent link, Zen); paused → resume; starting → wait for the agent
   (Windows sign-in can take a minute; progress lines go to stderr). Zen is
   entered if the VM isn't in Zen already (WacOS VMs stay in the desktop
   window, as the Programs grid does). A desktop window the user had open
   closes then (Zen and it share the input connection). Zen the runner
   entered or whose VM it started stays on with no window: runner work
   never opens the desktop window by itself (`RunnerZenHold`, docs/05
   "Mode transitions"; owner's first real Play, 2026-12-15). Any Zen also
   holds while a runner request uses its VM and for 10 s after the last
   one (`RunnerZenHold.linger`: the gap between FineWine's `channel`,
   `run-file`, `channel`, `play`).
   The agent connection is Zen's, so it closes whenever Zen ends (the user
   shows the desktop window or leaves Zen, the agent restarts). Steps
   before the program starts that start nothing in Windows are repeated on
   a fresh connection, up to 3 tries (`RunnerAgentLoss`, owner's Rainbow
   Six Siege Play, 2026-12-19: `run-file` failed with "agent connection
   closed: Zen mode ended", then `play` with "Windows did not mount the
   game disk …: agent connection closed: closed by the host"): staging a
   `run-file` drive (a new drive per try), adding and preparing a channel,
   plugging and mounting a game disk (unplugged again in between; the
   guest replaces a mount point it left), and a connection lost before
   `LaunchProcess`. Getting the fresh connection enters Zen again, which
   closes a desktop window the user opened meanwhile. Not repeated: a lost
   dependency install and `LaunchProcess` itself (either may have run).
   The runner prints the note `seemless: the connection to the Windows
   agent was interrupted; reconnecting` per retry.
3. The broker sends `LaunchProcess` (§2.7) and replies to the runner with
   `Started{launch_id, pid}`. With per-app hosts on, the program's windows
   become their own Mac app named after its exe (D14). FineWine's shortcut
   app does not itself become that Mac app; it only starts it (Q5).
4. Console output (`ProcessOutput`) is relayed to the runner's stdout/stderr
   → FineWine's log. GUI programs usually print nothing.
5. `ProcessExited{launch_id, exit_code}` → the runner prints the result and
   exits. **Wait semantics:** default `--wait tree` waits until the job
   object holding the program and its children is empty, like Steam's
   `waitforexitandrun`, so launchers that start the game and exit keep the
   prefix "running". `--wait process` waits for the first process only.
   Single-instance programs that hand over to an existing instance and exit
   at once end the launch at once (noted in the log).
6. **Multiple launches** are independent: each runner process is one
   launch; the broker keeps a table by launch id and by prefix (for
   `stop`/`running`). Two FineWine prefixes on one VM can run at once.
7. **VM gone mid-launch** (user shuts it down, crash, agent restart): the
   broker answers `Lost{reason}`, the runner exits 125. On agent
   reconnection launches are not re-adopted in v1 (the agent forgets job
   handles across restarts; Q7).
8. Seemless quits while launches run: it asks like it does for running
   programs today; launches end with 125 `Seemless quit` and the guest
   programs keep running in the VM unless the VM is shut down.

### 2.7 Agent and protocol changes (owned by the agent session)

Today `Launch` takes only an `app_key` from the latest list and returns an
`Ack`; `path`, `args`, `files` are refused, and launching goes through
Explorer so there is no process handle and no exit code (docs/06 "Session
agent: programs"). New, behind a new capability **`process.v1`**:

```proto
message LaunchProcess {            // H→G
  uint64 launch_id = 1;            // host-chosen, unique per connection
  oneof target { string app_key = 2; string path = 3; }
  repeated string args = 4;        // passed as argv; agent quotes them
  string working_dir = 5;          // empty = exe's folder
  enum Wait { WAIT_TREE = 0; WAIT_PROCESS = 1; }
  Wait wait = 6;
  bool capture_output = 7;         // console programs only
}
message ProcessStarted { uint64 launch_id = 1; uint32 pid = 2; string exe = 3; bool capturing = 4; }
message ProcessOutput  { uint64 launch_id = 1; bool stderr = 2; bytes data = 3; }
message ProcessExited  { uint64 launch_id = 1; uint32 exit_code = 2; bool terminated = 3;
                         uint64 output_dropped = 4; bool forced = 5; }
message TerminateProcess { uint64 launch_id = 1; bool force = 2; uint32 grace_ms = 3; }
```

As built (agent 0.0.17, Envelope 140–144; docs/06 "Session agent:
processes"). The design sketch had `bool exit_code_known` in
`ProcessExited`; it was dropped because the agent always holds the process
handle, so the exit is always observed. The contract's `exitCode: null` /
`exit unknown` (§2A.5) stays for runners that cannot observe it.

Guest implementation, all in the session agent:

- **Unelevated, as the user's shell would.** D16's invariant is "nothing
  inherits the elevated token". The agent creates the process with
  `PROC_THREAD_ATTRIBUTE_PARENT_PROCESS` = the session's `explorer.exe`, so
  the child gets Explorer's (filtered) token and Explorer as parent, and the
  agent still gets the process handle. Store apps (`app_key` is an AUMID):
  `IApplicationActivationManager::ActivateApplication` returns the pid; the
  agent opens it with `SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION`. A
  Start-menu `app_key` resolves to its `.lnk` target and arguments first.
- **Job object per launch** (completion port for "job empty"); `WAIT_TREE`
  ends on `JOB_OBJECT_MSG_ACTIVE_PROCESS_ZERO`. Processes started through
  COM/DDE by another process escape the job; that is accepted and
  documented. `JOB_OBJECT_LIMIT_BREAKAWAY_OK` is **on** since agent 0.0.25
  (2026-12-19): a child started with `CREATE_BREAKAWAY_FROM_JOB` leaves the
  job, as it would outside one. With it off Windows refused such a start with
  `ERROR_ACCESS_DENIED`: Ubisoft's game starter starts Ubisoft Connect that
  way, so Rainbow Six Siege exited 42 at once ("Failed to start Uplay
  executable, error code: 5" in Ubisoft's `game_starter_log.txt`). Children
  that don't ask to break away stay in the job, so `--wait tree` is
  unchanged for them.
- **Terminate:** graceful = `WM_CLOSE` to the launch's top-level windows
  (the windows model already knows pids), then after the host's grace
  `TerminateJobObject`; force = `TerminateJobObject` at once.
- **Output:** pipes only when `capture_output` and the exe's PE subsystem is
  console; chunks ≤ 4 KiB (S9 E5: small messages are cheap on
  virtio-serial), ≤ 64 KiB/s, ≤ 4 MiB per launch, then dropped with one
  note.
- **Validation in the guest:** `path` absolute (`X:\…`), on a local fixed
  drive or the SLRUN drive, no `\\?\`, UNC or device paths, no control
  characters, ≤ 1024 UTF-16 units, exists, extension `.exe` (`.msi` via
  `msiexec.exe /i`, `.bat`/`.cmd` via `cmd.exe /c` only for `run-file`);
  ≤ 64 args, each ≤ 4 KiB, total command line ≤ 32 KiB, no NUL. Quoting
  follows `CommandLineToArgvW` rules (Rust std's `Command` does this).
- Version bump (0.0.17 or whatever is next), sans-IO tests for validation,
  quoting, job bookkeeping and the state machine; golden proto tests.

### 2.8 Security

The guest is untrusted (docs/06); FineWine and the runner are the user's own
processes but their input is validated too.

- **Host, from FineWine (runner argv):** target must be an existing VM name
  (`VMStore`); `--prefix` absolute, existing, and contains `finewine.json`;
  `--path` is checked with the same rules as the guest (2.7) before it is
  sent; `--file` for `run-file` must be a regular Mac file ending `.exe` or
  `.msi`, ≤ 4 GiB (SLRUN limit); `tool` names from the fixed table only.
  Unknown flags are errors (127).
- **Host, from the guest:** `launch_id` must be one the broker issued on
  this connection (else drop and log); `pid` and `exit_code` are plain
  integers; `ProcessOutput.data` is capped as above and written as bytes to
  the runner's stdout (never interpreted, never a path or URL); unknown
  fields ignored. The guest can never make the host open a file, run a
  command or reach FineWine: data flows guest → broker → runner → FineWine's
  log file only.
- **Who may launch:** only processes of the same user (socket mode 0600 in a
  0700 directory, `getpeereid` uid match). That equals what `seemlessctl`
  can already do. The broker refuses targets that are quarantined
  (`Quarantine`) unless the user starts them in the app.
- **No new elevation:** programs run with Explorer's token; the elevated
  session agent only holds handles.

### 2.9 Configuration (D17)

- Nothing reads environment variables: not the runner (FineWine's `WINE*`
  are ignored, `--prefix` is passed explicitly), not the broker.
- Seemless settings: Settings ▸ General ▸ **FineWine** (Register Seemless as
  a FineWine runner: on/off, FineWine data folder [default
  `~/Library/Application Support/FineWine`], status line), mirrored by
  `seemlessctl finewine install-runner [--finewine-root <dir>] [--app <Seemless.app>]`,
  `finewine uninstall-runner`, `finewine status`.
- `install-runner` writes `<finewine-root>/Runtimes/seemless/runtime.json`
  (§2.2), pointing `root` at the Seemless.app being used, atomically, and
  nothing else of FineWine's. `uninstall-runner` refuses while a prefix's
  `finewine.json` names `runtimeID: "seemless"` unless `--force` (then
  FineWine falls back to its built-in runtime for those prefixes, which
  can't run guest-only programs, so the force path warns). Moving
  Seemless.app: the runner checks `root` on `hello` and the app rewrites the
  file at start when it is registered.
- Per-launch choices are FineWine's per-prefix and per-program settings
  passed as typed flags (`--wait`).

### 2.10 Licensing

- FineWine is GPL-3.0; Seemless is MIT. The runner contract is a command
  line + JSON + a data file (`runtime.json`): separate programs talking at
  arm's length, which the GPL FAQ treats as an aggregate, not a combined
  work. Rules: **no FineWine source is copied into `kit/`, `app/` or
  `guest/`**, and Seemless doesn't link FineWine code; FineWine doesn't link
  Seemless code. The runner's JSON schema is written fresh in this doc.
- The FineWine-side changes (§2.2) are FineWine code under its GPL-3.0 in
  its repo.
- No new dependency for Seemless → **no THIRD_PARTY.md or versions.lock
  change**. If a FineWine version check is ever needed, FineWine's version
  is read from its Info.plist, as data.
- The owner holds the copyright on both projects, so relicensing pieces is
  possible, but the design doesn't rely on it.

### 2.11 Work in Seemless, in order (features before UI)

1. **Agent (`process.v1`)**: §2.7, with the agent session (it owns agent
   versions). Rust tests; `seemlessctl agent launch --path … [--arg] [--wait]`
   prints started/output/exit (works against the mock agent too:
   `proto/mock/` script support for `LaunchProcess`).
2. **kit**: `SeemlessKit/FineWine/`:
   - `RunnerContract` (argv parsing, validation, exit-code mapping, JSON
     encoders) with unit tests;
   - `FineWineRegistration` (write/remove/check `runtime.json`, scan
     prefixes for `runtimeID` users) with tests on a temp root;
   - `RunnerBroker` (socket server, launch table, `LaunchProcess` over an
     `AgentClient`) with tests against `mock-agent`;
   - `seemlessctl finewine install-runner|uninstall-runner|status` and the
     `seemless-finewine-runner` executable target.
3. **App**: host the broker in `AppModel` (it already owns per-VM agent
   access, `programWork`), the `--runner-broker` launch argument, Settings ▸
   General ▸ FineWine, quit confirmation that counts runner launches, VM
   page Info line "Used by FineWine prefixes: …" (read from FineWine's
   prefixes, read only).
4. **Bundle**: `build-app.sh` and `package-release.sh` copy and sign the
   runner; `audit-bundle.sh` knows it.
5. **FineWine** (Track F, FineWine repo, in parallel from the start): §2.2 against §2A.

The Programs grid needs no change: it already lists what `runner programs`
returns, and FineWine shows the same list in its own style.

## 2A. Runner contract v1 (pinned)

**Both sides build against this section** (owner, Q1: "Yes, in parallel").
It is normative: where §2 and §2A differ, §2A wins. Changing anything here
needs both sides to agree, and a breaking change bumps `runnerProtocol` to 2.
Additive changes (a new optional JSON key, a new command, a new optional
flag) keep protocol 1, so **readers must ignore JSON keys they don't know**.
Seemless's contract test (§2A.8) checks the Seemless side against this text.

### 2A.1 `runtime.json`, format 3, `kind: "runner"`

```json
{
  "formatVersion": 3,
  "kind": "runner",
  "id": "seemless",
  "name": "Seemless VM",
  "version": "0.1.0",
  "root": "/Applications/Seemless.app",
  "runner": "Contents/Helpers/seemless-finewine-runner",
  "runnerProtocol": 1
}
```

| Field | Type | Rule |
|---|---|---|
| `formatVersion` | number | `3`. A runner description with a lower number is refused |
| `kind` | text | `"runner"`. Absent, or `"wine"`, means a Wine runtime exactly as in format 2 |
| `id` | text | As format 2 (letters, digits, `.`, `-`, `_`). Seemless always writes `seemless` |
| `name` | text | Shown in FineWine. Seemless writes `Seemless VM` |
| `version` | text | The Seemless version that wrote the file. Shown only |
| `root` | text | Required. Absolute path (or `~/…`) of an existing folder: the Seemless.app bundle |
| `runner` | text | Required. Relative to `root`, no leading `/` or `~`, no `..`; must be an executable file |
| `runnerProtocol` | number | Required. `1` |
| `loader`, `server`, `libraryPath`, `environment`, `graphics`, `prefixSetup` | — | Must be absent for `kind: runner`; FineWine refuses the file otherwise |
| `capabilities` | list | Absent or `[]`; treated as `[]` |

FineWine offers the runtime only when all of that holds **and** `runner
hello` (§2A.4) exits 0 within 5 s with `"protocol"` equal to
`runnerProtocol`. Seemless writes the file only through
`seemlessctl finewine install-runner` or its Settings toggle, to
`<FineWine data>/Runtimes/seemless/runtime.json`, atomically (temp file +
rename), with nothing else in that folder.

### 2A.2 Per-prefix and per-program fields in `finewine.json`

| Field | Where | Type | Rule |
|---|---|---|---|
| `runtimeID` | `PrefixMetadata` (exists) | text | The runner runtime's `id` (`seemless`) |
| `runnerTarget` | `PrefixMetadata` (new) | text, optional | A target `id` from `runner targets`. Required to launch when `runtimeID` names a runner runtime; FineWine asks for one when it is missing. Ignored for Wine runtimes. Several prefixes may name the same target (owner, Q3) |
| `runnerKey` | `Program` (new) | text, optional | A program `key` from `runner programs`. When set, launch passes `--app-key`; else `--path windowsPath` |
| `windowsPath` | `Program` (exists) | text | For a runner prefix, the program's path **in the guest** (`C:\Program Files\…\X.exe`), or the `path` from `runner programs` (may be empty when `runnerKey` is set) |

The runner writes nothing into the prefix folder; FineWine owns it.

### 2A.3 How FineWine runs the runner (all commands)

- `argv[0]` = the `runner` path; `argv[1]` = the command; then options.
  Every option is `--name` followed by its value as **the next argv
  element** (never `--name=value`). `--arg` may repeat; order is kept.
  Flags without a value: `--force`. Unknown commands or options, a missing
  required option, or a repeated non-repeatable one → exit **127**.
- **Environment:** FineWine passes only its inherited list (`PATH HOME USER
  LOGNAME TMPDIR LANG LC_ALL SHELL`). The runner reads **no** environment
  variable (D17); `WINE*`/`FINEWINE_*` mean nothing to it.
- **stdin** is `/dev/null`. **cwd** is the prefix folder (unused).
- **stdout:** for query commands (`hello`, `targets`, `check`, `programs`,
  `stop`, `running`) exactly one UTF-8 JSON object and a newline, nothing
  else. For run commands (`launch`, `run-file`, `tool`) the program's console
  output (stdout bytes), raw and possibly empty.
- **stderr:** human-readable lines starting `seemless: ` (progress such as
  `seemless: vm: starting "Windows 11"` (§2A.12), notes, and for run commands one final
  line, §2A.5). For run commands the program's stderr bytes are passed
  through too. FineWine writes stdout and stderr into the launch log (as
  today, one file) and never parses stderr.
- **Closed pipes (2026-12-15):** FineWine may close stdout or stderr at
  any time. The runner ignores SIGPIPE and writes with `write(2)`; once a
  stream's reader is gone (EPIPE or any other write error) everything for
  that stream is dropped and the runner carries on: the launch goes on, the
  result file is written and the exit status is the §2A.5 one. (Before
  this, `FileHandle.write` raised `NSFileHandleOperationException` on
  EPIPE and the runner aborted mid-launch, e.g. on a progress note.)
- **Common options:** `--prefix <abs Mac path>` (an existing folder holding
  `finewine.json`), `--target <id>`. Text values: valid UTF-8, no NUL or
  other control characters, ≤ 1024 bytes unless stated.
- **Seemless-only test option:** `--root <abs path>` (any command) points
  the runner at a throwaway Seemless storage root and its own broker socket
  (`/tmp/seemless-<uid>/runner-<hash>.sock`), for the contract test and
  checks; FineWine never passes it. Without it the runner uses Seemless's
  storage-folder setting, else the default. Not part of contract v1.
- **Timing:** `hello` answers in ≤ 5 s, `check`, `targets`, `running`,
  `stop` in ≤ 15 s; `programs` and the run commands may start the VM (owner,
  Q7) and take minutes, printing progress to stderr.

### 2A.4 Commands

| Command and options | stdout (query) / effect (run) | Exit |
|---|---|---|
| `hello` | `{"protocol":1,"runner":"seemless","version":"0.1.0"}` | 0 |
| `targets` | `{"targets":[{"id":"Windows 11","name":"Windows 11","state":"stopped","note":null}]}`. `state`: `stopped`, `starting`, `running`, `paused`, `unavailable` (with `note`, e.g. a WacOS or quarantined VM) | 0 |
| `check --prefix P --target T` | `{"ok":true}` or `{"ok":false,"reason":"no VM named 'X'"}` | 0 when ok, 1 when not |
| `launch --prefix P --target T (--app-key K \| --path W) [--cwd W] [--arg A]… [--wait tree\|process] [--result F]` | Starts the program in the guest, in Zen with per-app hosts (Q5); waits per `--wait` (default `tree`: until the program and every process it started have ended) | §2A.5 |
| `run-file --prefix P --target T --file M [--arg A]… [--wait tree\|process] [--result F]` | Runs the Mac file `M` (`.exe` or `.msi`, regular file, ≤ 4 GiB) in the guest | §2A.5 |
| `tool --prefix P --target T --tool N [--result F]` | `N` ∈ `regedit`, `control`, `taskmgr`, `cmd`, `notepad`, `explorer`, `appsfeatures` (the guest's Installed apps page), `settings` (Seemless's VM Settings window; nothing runs in the guest, exits 0 at once) | §2A.5 |
| `programs --prefix P --target T --icons D` | `{"programs":[{"key":"…","name":"Notepad","path":"C:\\Windows\\System32\\notepad.exe","source":"start_menu","icon":"3f2a….png"}]}`. `source`: `start_menu` or `store`; `path` may be `""`; `icon` is a file name in the existing folder `D` (256 px PNG) or `null`. Same list as the Programs grid's **Apps** filter | 0; 125 on failure |
| `stop --prefix P --target T [--force]` | Ends every launch started for `P`: windows asked to close, the rest ended after 10 s (Q4); `--force` ends them at once. Never stops the VM. `{"stopped":2}` | 0 |
| `running --prefix P` | `{"running":[{"launch":"7","name":"Game.exe","pid":4312}]}` | 0 |

Guest path values (`--path`, `--cwd`, `path`): absolute `X:\…` with a
drive letter, backslashes, no `\\?\`, UNC or device paths, no control
characters, ≤ 1024 UTF-16 units; `--path` ends in `.exe`. `--arg`: at most
64, each ≤ 4096 bytes, no NUL. Invalid → 127 before anything starts.
`--app-key`: ≤ 1024 bytes, no control characters or `"`.

### 2A.5 Exit status, final line and result file (run commands)

| Process exit status | Meaning | `result.status` |
|---|---|---|
| program's exit code `& 0xFF` | The program ran and its exit was observed. A program that really exits 125–127, 137 or 143 is told apart by the result file | `exited` |
| 0 | The program was started but its exit code could not be observed (`exitCode` is `null`) | `exited` |
| 143 | Ended by `stop`, SIGTERM/SIGINT/SIGHUP or Seemless quitting, after closing gracefully | `terminated` |
| 137 | Ended by force (`stop --force`, or the 10 s grace ran out) | `terminated` |
| 125 | Runner or VM failure: Seemless not startable, no such target, VM failed to start, agent too old, VM stopped or agent lost while waiting | `failed`, `failure: "runner"` or `"vm"` |
| 126 | The guest refused to start it: not found, not allowed, not an executable | `failed`, `failure: "refused"` |
| 127 | Usage: bad command, options or values | `failed`, `failure: "usage"` |

Final stderr line, always last: `seemless: exit 3221225477 (0xC0000005)`,
`seemless: exit unknown`, `seemless: terminated`, or
`seemless: failed vm: VM 'Windows 11' did not start`.

`--result F` (absolute Mac path; its folder must exist): written once at
the end, atomically, mode 0600, UTF-8 JSON:

```json
{
  "protocol": 1,
  "status": "exited",
  "exitCode": 3221225477,
  "exitCodeHex": "0xC0000005",
  "pid": 4312,
  "failure": null,
  "reason": null,
  "started": "2026-12-14T18:00:00Z",
  "ended": "2026-12-14T18:20:31Z"
}
```

`exitCode` (0…4294967295) and `pid` are `null` when unknown; `failure` is
`null`, `runner`, `vm`, `refused` or `usage`; `reason` is one line of text
or `null`; `started` is `null` when nothing started. On exit 127 the file is
written only if `--result` itself parsed.

### 2A.6 Signals and lifetime

- The runner process lives exactly as long as the launch (per `--wait`).
- SIGTERM, SIGINT, SIGHUP: end the launch gracefully (windows asked to
  close), force after 10 s, then exit 143 or 137 (or the program's own code
  if it exited by itself in that time).
  Before the program started (Seemless or the VM still starting): exit 143
  at once and nothing is started (§2A.12).
- SIGKILL: Seemless notices the runner is gone and ends the launch the same
  way (graceful, forced after 10 s), so the guest program never outlives a
  runner FineWine thinks has ended (Q4).
- Seemless's own connection to the agent changing (Zen handing over to the
  desktop window and back) does not end or orphan the launch: the agent
  holds it 120 s and the broker adopts it on the next connection (agent
  0.0.31, docs/06 "Session agent: processes"); the runner sees one
  `seemless: the connection to the Windows agent was interrupted;
  reconnecting` line. If nothing adopts it, the agent ends it, and the
  runner exits `failed vm` as before.
- The VM keeps running after the last launch (Q7).

### 2A.7 What FineWine must not expect

No environment variables in either direction, no files written into the
prefix, no Steam entries, no Wine processes (`.finewine-alive`, `ps`
`WINEPREFIX` and `wineserver -k` don't apply: FineWine tracks runner pids
and calls `stop`), and no stdout on query commands beyond the one JSON
object.

### 2A.8 Contract test (Seemless side)

`kit/Tests/SeemlessKitTests/FineWineRunnerContractTests.swift` runs the
**built** `seemless-finewine-runner` the way FineWine will (argv, the
inherited environment only, stdin `/dev/null`, cwd = a temp prefix with a
`finewine.json`) against a throwaway `--root` with a test broker on the
`mock-agent`. It covers: every command's JSON against fixtures in
`kit/Tests/SeemlessKitTests/Fixtures/finewine-runner-v1/`; every exit
status in §2A.5 (mock scripts for exit 0, 7, `0xC0000005`, refused, VM
lost, unknown exit); the result file; the final stderr line; SIGTERM → 143,
grace expiry → 137, SIGKILL → the mock sees `TerminateProcess`; stdout
and stderr closed by the reader before the run and before a SIGTERM → the
same status and result file (§2A.3 "Closed pipes"); 127 for
each validation rule; and that the runner reads no environment variable
(it is run with a poisoned environment and must behave the same). The same
fixtures are what the FineWine side's tests can use (MIT data, usable in a
GPL repo). `install-runner` output is checked against §2A.1 by its own
test.

### 2A.9 Named byte channels (`channel.v1`, additive, 2026-12-15)

Added by owner decision Q11 (§3) for Steam games in a VM (S9 shape B), and
agreed between the Seemless runner session and the S9 shape-B session
(FineWine side). It is additive, so the protocol stays 1. Nothing in it is
Steam- or FineWine-specific.

**Feature.** A runner that has it lists it in `hello`:
`{"protocol":1,"runner":"seemless","version":"…","features":["channel.v1"]}`.
`features` is optional, and absent means `[]`. FineWine calls `channel`
only when `channel.v1` is listed; otherwise it tells the user that the
feature needs a newer Seemless.

| Command and options | stdout | Exit |
|---|---|---|
| `channel --prefix P --target T --name N` | `{"socket":"/tmp/seemless-501/chan/…sock","port":"app.seemless.chan.N"}` | 0; 125 runner/VM failure (also: socket directory not owned by the user, not mode 0700, or a symlink); 126 refused; 127 usage |

- **What it is:** a raw, ordered, reliable byte stream between a Unix
  socket on the Mac and a virtio-serial port in the guest. Seemless carries
  the bytes and never reads, keeps or logs them. No proxy sits in the path:
  the socket is QEMU's socket chardev.
- **`--name`:** `[a-z0-9-]{1,32}`. The guest opens
  `\\.\Global\app.seemless.chan.<name>`.
- **Starting:** `channel` is a query command, but like `programs` it may
  start the target VM and take minutes, with progress on stderr. When it
  returns, the port exists in the running guest, the signed-in user's
  programs can open it, and QEMU is listening on the socket.
- **Guest access (built 2026-12-15, agent 0.0.20):** vioserial's own
  device ACL admits only SYSTEM and elevated administrators, so an
  unelevated program, such as one started by `launch`, got
  `ERROR_ACCESS_DENIED` even asking for no access at all. On every `channel` call
  the broker sends the agent's service `PrepareChannel` (capability
  `channel.v1`, docs/06 "Service: byte channels"). The service, as SYSTEM, sets
  the port's DACL to `D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;IU)`
  (interactive users read/write, as for the agent's own pipe). That change
  lives on the device object: a Windows restart in the same QEMU puts the
  driver's ACL back (seen on wp42), so **FineWine must call `channel`
  before every launch**, not only once per VM run. Older guest tools
  (pinned 2026-12-15): status 125, `failure: "vm"`, and the final line
  starts with `seemless: failed vm: the guest tools are too old for
  channels` (today it goes on ` (needs 0.0.20 or later; run seemlessctl
  tools update)`; match the start only). The port has been added by then;
  a later `channel` after the update returns it. Since 2026-12-15 an
  agent older than the bundled guest tools is updated in place by itself
  before a `launch`, `channel`, `run-file` or `play` (the app's
  `RunnerHost`, `seemlessctl finewine broker`; docs/06 "Automatic tools
  updates"), so "too old" now means that update failed or is backing off
  (`seemlessctl tools info` shows why) or the bundle's tools are older
  than the feature. FineWine's fallback stays VM ▸ Actions ▸ Install
  Seemless Tools or `seemlessctl tools update --name <vm>`.
  `launch` and `run-file` need agent 0.0.17 and work on 0.0.18.
- **Lifetime:** a channel stays until the VM's QEMU process exits (stop,
  crash, or Seemless stopping the VM). A reset inside the same QEMU process
  keeps it: Seemless's `vm restart` and a reboot started in Windows are
  both QMP `system_reset`. A cold start has no channels. Sockets are
  removed when the VM stops.
- **Idempotent:** while a channel exists, calling `channel` again with the
  same target and name returns the same socket and port and adds nothing.
  The socket path is built from the VM and the name, with no random part.
  So FineWine calls `channel` before every launch, and reconnects when the
  socket gives EOF.
- **Refusals (126):** the VM already has 4 channels (v1 cannot remove one,
  so the cap bounds the leak; the bus has 31 ports and Seemless uses 2).
  Also refused when the VM is quarantined with the guest agent off, or with
  Files off, because a channel is a data path as capable as file transfer
  (docs/07). An unquarantined VM is always allowed. The final stderr line
  says which case applies, as for the other commands.
- **Socket:** in `/tmp/seemless-<uid>/chan/`. The runner checks that the
  directory is owned by the user, mode 0700 and not a symlink, else it
  exits 125. The socket is mode 0600 and its path stays under the
  `sun_path` limit.
- **Mac side:** QEMU serves one client at a time, and its chardev listens
  with a queue of one. Once QEMU has taken the first client, a second
  connection waits in the queue until the first closes, and gets no bytes
  before then; a further one is refused (`ECONNREFUSED`, seen in the
  integration test). FineWine must not open two connections at once.
- **Guest side:** any guest program may open the port (one opener at a
  time).
  - Guest writes fail while no Mac client is connected (S9 E5: error
    554); the guest program must retry.
  - A read may return bytes left unread in the virtqueue from an earlier
    Mac client.
  - Reads and writes must stay at or under 4 KiB each: a 128 KiB
    `ReadFile` failed with error 1450 (S9 E5).
  - Open the port with `CreateFileW` (P/Invoke from .NET). .NET
    Framework's `File.Open` refuses `\\.\Global\…` device paths (S9,
    2026-12-15).
  - When the guest isn't reading, a Mac sender blocks in `send`, and QEMU
    holds the bytes without losing them. Whether a later guest opener gets
    bytes left from an earlier, timed-out sender is not settled, so start
    the guest side first and say hello, as FineWine does.
- **Not part of v1:** framing, authentication beyond the socket's file
  mode, removing a channel early, and any change to `launch`, `stop` or
  `running`. `stop` does not close channels.
- **Contract test (§2A.8; built, `FineWineRunnerContractTests`, fixture
  cases `channel*`; real QEMU in `GuestChannelsIntegrationTests`):**
  - `hello` lists `channel.v1`;
  - `channel` JSON against a fixture;
  - the same name gives the same socket;
  - name validation gives 127;
  - a fifth channel gives 126, and so does a quarantined VM with the agent
    or Files off;
  - socket and directory modes, with 125 for a bad directory;
  - bytes echo through a mock guest end;
  - a second client gets no bytes while the first is connected.

**How FineWine uses it (for information).** For a Steam game whose prefix
is on the runner:
1. FineWine calls `channel --name steam` and starts its Mac proxy on the
   socket. The proxy loads the runtime's lsteamclient bridge and Mac
   Steam's client library, and is FineWine's trust boundary.
2. FineWine calls `launch --path C:\FineWine\steam\fwsteam.exe --arg … --arg
   -- --arg <game exe> …`. Its guest helper talks to the proxy over
   `app.seemless.chan.steam`.
3. To put its guest files and a copy of the game into the guest (PoC),
   FineWine uses `run-file` and a second channel, `files`.

All of that code is in FineWine (`runtime-extras/steam-bridge/vm/`).

**Seemless side as built (2026-12-15; §6 has the run).** Kit
`GuestChannels` (`kit/Sources/SeemlessKit/GuestChannels.swift`):
- **Hot-add:** QMP `chardev-add` (id `seemless-chan-<name>`, a unix socket
  server) and `device_add virtserialport` (id `seemless-chandev-<name>`).
  This goes through the owner's QMP or the control monitor (`ctl.sock`),
  never the input monitor. The chardev label is never `seemless-input`, so
  a channel can't send guest input (QEMU patch 0006).
- **Names:** existing channels are the `seemless-chan-*` chardevs
  (`query-chardev`).
- **Socket file:** `/tmp/seemless-<uid>/chan/<sha256(VM folder)[0..6]>-<name>.sock`.
  An old socket of ours is replaced, and anything else in the way is
  refused (125).
- **Cleanup:** the VM's sockets are deleted when QEMU exits and before it
  starts.
- **Where it runs:** the app's broker (`AppModel.runnerChannel`) starts
  the VM as for a launch and waits for the agent first. `seemlessctl
  finewine broker` does the same on a running VM. With `--agent-socket`
  (a mock agent) each channel is an echo socket.

### 2A.10 `run-file` in detail (pinned 2026-12-15, WP6.9d)

§2A.4's row stands; this pins what v1 left open. Nothing new on the
command line, so no feature string.

- **The Mac file (`--file M`):** absolute path to a regular file, not a
  symlink or folder, ending `.exe` or `.msi` (any case), at most 4 GiB.
  Anything else is 127 before anything starts. The broker checks it again.
  A bigger file gives `seemless: failed usage: --file: larger than 4 GiB`.
- **Only M is copied.** An installer that needs files beside it (a
  setup.exe with a data folder, an `.msi` with external `.cab` files)
  fails in the guest, and its own error ends as the program's exit code,
  not as a runner refusal. A folder variant would be a new feature, not a
  change to `run-file`.
- **Where it lands:** at the root of a new read-only removable USB drive
  per call (FAT32, labelled `SLFILE`; it holds M and a marker file only).
  It is not an "Open in Seemless" drive (`SLRUN`, request file), so the
  guest's elevated `\Seemless\Launcher` task never runs it a second
  time. The drive letter varies; Seemless finds it by a marker file. The
  guest file name is M's name made Windows-safe: `<>:"/\|?*` and control
  characters become `_`, leading and trailing dots and spaces go, a
  reserved device name (CON, NUL, COM1…) gets `_` in front, the extension
  is lower-case, the stem at most 120 characters. Usually it is unchanged.
- **How it runs:** like `launch` (§2A.4, §2A.5): `--arg`, `--wait`,
  `--result` and every exit status. Unelevated, Explorer as parent. An
  `.exe` runs directly, an `.msi` as `msiexec.exe /i <file> <args>`; an
  `.msi` that needs administrator rights shows Windows' own consent prompt
  in the guest. Seemless never elevates. The working folder is the drive's
  root.
  Windows' own policies still apply: with Smart App Control on, Windows
  blocks unsigned programs such as fwsteam.exe wherever they run from
  (wp42 has it off; S9, 2026-12-15).
- **Drive lifetime:** the drive stays while any `run-file` program on that
  VM still runs. At a later `run-file`, drives at least 120 s old are
  unplugged unless a `run-file` program still runs; all of them go when the
  VM stops. A program that must outlive this copies itself to C: (fwsteam
  `--install` does).
- **Timing:** it may start Seemless and the VM like `launch`, then copies M
  into a drive image (about disk speed) and waits up to 30 s for Windows to
  show the drive, with progress lines on stderr.
- **Refusals:** 126 when the VM is quarantined with Files or the agent off,
  checked before anything starts (the `channel` rule). 125 when Windows
  doesn't show the drive within 30 s or QEMU can't take it.
- **Where it runs:** in Seemless.app's broker, and in `seemlessctl
  finewine broker` (VM must be running; it does not start VMs). With a mock
  agent the file runs as `E:\<guest name>`.
- **Checked (2026-12-15):** through the app on wp42, a test exe ran
  unelevated from `D:\` with its arguments and exit code (19.4 s from a
  stopped VM, 4.7 s after). The S9 stand-in Steam test through the app:
  fwsteam.exe from the `SLFILE` drive installed itself and received
  steamclient64.dll over `files` (20.4 s from stopped, 6.6–8.0 s after);
  play over `steam` took 2.2–5.6 s, 38 calls, 0 refused.
- **Contract test:** `cases.json` cases `run-file*` (exit code and output,
  a reserved name, `.dll`, a folder, a symlink, a missing or relative
  file, quarantine).

### 2A.11 `play`: run a game from its Mac folder (`play.v1`, pinned 2026-12-15)

Owner (2026-12-15): the game folder is mounted in the guest, not copied;
the game's dependencies are installed there; writes are allowed; the
folder leaves the guest whenever the game ends. Agreed with the FineWine
and S9 sessions. Additive: `hello` lists `"play.v1"`. Design and
measurements: [S7-shared-folders.md](S7-shared-folders.md) §4–§7.

`play --prefix P --target T --folder M --mount-at W --path G [--cwd G] [--arg A]… [--deps auto|none] [--wait tree|process] [--result F]`

- **`--folder M`:** the game's Mac folder (Steam's install folder):
  absolute, a real folder (not a symlink), not `/` and not the home
  folder itself. Seemless shows it in the guest as an exFAT volume built
  from it (symlinks and names Windows can't take are left out and logged),
  labelled `SLGAME` (`GAME` before 2026-12-15; writes kept from then keep
  it) so the app can dismiss Windows' AutoPlay toast for it (docs/05
  "Notifications").
- **`--mount-at W`:** where the game appears in Windows, known before
  `play` starts: an absolute path on C: (`C:\FineWine\steam\games\<appid>`),
  ≤ 200 UTF-16 units, no `..`, not under `C:\Windows`, `C:\Program Files*`,
  `C:\ProgramData` or `C:\Users\*\AppData`. It must not exist or be an
  empty folder; no link or junction on the way. The agent's service mounts
  the volume there (an NTFS mount point), records it, and removes it at
  unmount and at every agent start, so no stale mount survives a reboot.
  The path is stable for the whole launch. FineWine passes the same path
  to fwsteam-proxy's `--map` before `play` starts.
- **`{game}`** in `--path`, `--cwd` and every `--arg` is replaced by
  `--mount-at`'s path (no trailing backslash). `{{game}}` gives a literal
  `{game}`.
- **`--deps auto`** (default): after the mount and before the game
  starts, Seemless reads every `installscript*.vdf` in the game folder and
  under `_CommonRedist`, plus Steam's `<appid>_install.vdf` in the game
  folder (Rainbow Six Siege's Ubisoft Connect, 2026-12-15) ("Run Process"
  entries; entries sharing a `HasRunKey` with different
  `MinimumHasRunValue`s are separate), runs each one this
  VM has no record of from the game disk through the service (as SYSTEM,
  hidden, with Steam's own `command N` arguments; `.msi` via
  `msiexec /i … /qn`; `.bat`/`.cmd` via `cmd.exe /d /v:off /s /c` (agent
  0.0.31; Siege's Easy Anti-Cheat `install.bat`; no `%`, `!`, `^` in the
  path and no cmd metacharacters in the arguments); the game's own
  installers, nothing bundled) and
  records it in `vms/<name>/game-dependencies.json` (by Steam's
  `HasRunKey`, else the installer path and arguments). Entries for 32-bit
  Windows only are skipped; an installer outside the folder
  (`%INSTALLDIR%` missing, `..`, links, not `.exe`/`.msi`/`.bat`/`.cmd`) is skipped with
  a `deps: skipped:` line. Exit codes 0, 1638, 1641 and 3010 count as
  installed. Progress lines on stderr start with `seemless: deps: `
  (`seemless: deps: VCRedist2019: installing`, `…: installed`,
  `…: already installed`, `seemless: deps: none declared`). A dependency
  that fails: 126, final line `seemless: failed refused: dependency
  <name>: <installer> exited <n> (<hex>)`; the disk is unmounted as for
  any failure. `--deps none` skips it. Agent message: `InstallDependency`
  (docs/06).
- **Agent:** the guest tools 0.0.21 (`gamedisk.v1`); older tools are
  updated by themselves first (§2A.9's rule).
- **Running:** as `launch` (§2A.4, §2A.5): unelevated, Explorer as parent,
  `--wait tree` by default, the same exit statuses, signals and result
  file.
- **Unmount** (owner): when the process tree ends (then a 5 s grace for
  stray children), on `stop`/143/137, when the runner is killed, when
  Seemless quits, when Windows restarts, when the VM stops. Unplugging never
  waits for the guest: files still open fail with an I/O error.
- **Writes:** kept aside while the game runs, applied to M after Windows
  unmounts the volume cleanly (S7 §4b: per file, atomic, journalled). The
  result file gains `"writes": "none" | "saved" | "pending"` and
  `"writesReason"`. `pending`: the session ended without a clean unmount
  (the VM died, the volume was left dirty or failed a check): M is
  unchanged, the writes are kept, and stderr says so once before the final
  line (`seemless: game writes not saved yet: <reason>`). The next `play`
  of the same folder shows Windows the volume as that session left it, so
  its writes are applied at that run's clean unmount; or the user applies
  or discards them with `seemlessctl game-disk pending|apply|discard`
  (`apply` takes only a clean volume; a dirty one is repaired by Windows'
  `chkdsk` at the next `play` of the folder, then applied at its end).
  `writes`/`writesReason` are also in the result of a `play` that failed
  after its disk existed.
  Kept writes are applied only while M is as it was at that mount (every
  file's size and modification time checked); otherwise they stay pending
  and the line says why.
- **Errors:** 127 for bad options (`--folder`, `--mount-at`, `--path`);
  126 for quarantine (Files or the agent off), for a folder or `--mount-at`
  path already used by a running `play` (final line `seemless: failed
  refused: <M> is already in use by another play`), for a folder Seemless
  can't show (with the reason) and for a failed dependency; 125 for VM,
  agent or runner failures. Guest tools without play: 125, final line
  starting `seemless: failed vm: the guest tools are too old` (the same
  start as `channel`'s; FineWine matches that start).

### 2A.12 VM progress lines (`seemless: vm: …`, additive, pinned 2026-12-15)

Owner: FineWine may start the VM, with a loading window while it does.
The runner already starts Seemless and the VM; these lines say how far it
is, for that window. Every command that may start things prints them on
stderr before the program runs or the result is printed: `launch`,
`run-file`, `play`, `channel`, `tool`, `programs`. Exact forms (UTF-8, the
arrow is U+2192, the VM is the target id in double quotes, `"` in it
written `'`):

| Line | Meaning | Step |
|---|---|---|
| `seemless: vm: starting Seemless` | the runner is opening Seemless.app | 1 |
| `seemless: vm: starting "Windows 11"` | the VM was stopped; Seemless starts it | 2 |
| `seemless: vm: resuming "Windows 11"` | the VM was paused | 2 |
| `seemless: vm: waiting for Windows` | Windows is booting or signing in, or the agent isn't up yet | 3 |
| `seemless: vm: Windows hasn't started; showing the screen of "Windows 11"` | 60 s after the runner started the VM, Windows' kernel still hasn't run: Seemless shows the VM's screen, as something there may need the user (boot manager recovery, BitLocker, firmware) | 3 |
| `seemless: vm: Windows didn't start; restarting "Windows 11"` | 3 min after the start it still hasn't: the VM is forced off and started once more | 3 |
| `seemless: vm: updating Seemless Tools 0.0.20 → 0.0.21` | the guest tools are older than Seemless's; updated first (~10–20 s) | 4 |
| `seemless: vm: ready` | the agent answers; the command goes on | 5 |

- Steps come in this order; any may be skipped; each line is printed at
  most once per invocation (step 3 has three lines, in table order). `ready` comes exactly once and is the last vm line.
- **VM already running and ready:** `seemless: vm: ready` is the only vm
  line. FineWine opens its loading window only for a vm line other than
  `ready`, and closes it at `ready` or at the final line.
- No percentage: a boot has no honest one. Use the step number if a bar
  is wanted. Other `seemless:` lines (tool-update details, `copying …`)
  may appear between them; they are notes, not steps.
- **Failure:** no `ready`; the final line is `seemless: failed vm: <one
  line>` and the exit status 125 (§2A.5), `failure: "vm"` in the result
  file (`runner` when Seemless itself can't be started). Reasons:
  - `"Windows 11" is already running in another Seemless or seemlessctl`
    (fails at once; Zen needs guest input, which only the starting process
    has);
  - `couldn't start "Windows 11": its disk is in use by another program`;
  - `couldn't start "Windows 11": QEMU failed: <its last line>` (firmware
    and other start errors), `…: attached media not found: <paths>`;
  - `Windows in "Windows 11" didn't answer within 5 minutes`;
  - `Seemless did not answer within 30 s` (`failed runner:`).
- **Windows stuck before it starts** (added 2026-12-15): only for a VM the
  runner started. The runner reads QEMU's registers every 5 s from 60 s on
  (`BootProbe`: Windows' kernel has run once the other vCPUs have). Not
  started at 60 s: Seemless opens the VM's desktop window and doesn't hide
  it behind Zen while Windows hasn't started (owner: never hide anything
  that needs the user), printing `showing the screen of`. Not started at
  3 min and nobody clicked or typed in that window in the last minute:
  forced off and started once more (`restarting`), nothing of Windows
  runs yet, so nothing is lost; the 5-minute wait starts again. While the
  user clicks or types there the wait goes on and there's no restart.
  When Windows starts, Zen takes over and the window closes. Owner's
  'Windows 11', 2026-12-15: after a cut-short shutdown the next boot sat
  in the firmware for good (Windows Boot Manager wrote `BOOTSTAT.DAT`, the
  boot went no further, the screen stayed on the firmware logo); a fresh
  start booted. Checked through the runner on a clone of that disk:
  restart at 181 s, `ready` at 254 s, the program ran; on a VM with an
  VM with an empty disk (firmware never finds Windows): desktop window
  opened at 61 s (CGWindowList; its picture not seen), closed at the
  restart at 181 s, opened again 60 s later; `failed vm: Windows in "nb"
  didn't answer within 5 minutes` at 481 s. Showing the screen brings
  Seemless forward, so its main window comes to the front as well. A
  desktop window opened while a Zen attempt was under way used to give way
  to it silently; the runner now waits for that attempt to end first.
- **Cancel while it starts:** SIGTERM/SIGINT/SIGHUP before the program
  started ends the runner at once: final line `seemless: terminated`, exit
  143, result file `status: "terminated"` with `pid` and `started` null.
  The broker never starts the program for a cancelled run (also if the
  runner was SIGKILLed). Seemless and the VM keep starting (Q7); the next
  command finds them further along. A signal while the runner is still
  opening Seemless takes effect once Seemless answers (normally 1–2 s, at
  most 30 s).
- **Seemless shows no window of its own meanwhile:** the VM runs in Zen
  held by the runner (`RunnerZenHold`, §2.6); its desktop window opens
  only if the user opens it. FineWine's window is the only UI.
- Fixtures: `vm-progress.json` (transcripts: cold start, stopped, paused,
  tools update, already running, repeats, the failures) and `vmLines` in
  `cases.json` (the mock rig's VM is running: `ready` only, none on a
  failure before the agent). Code: kit `RunnerVMProgress`,
  `RunnerVMFailure`; tests `RunnerVMProgressTests` and the contract test.
- Checked on wp42 with build/app (2026-12-15): cold start (Seemless not
  running, VM stopped) `starting Seemless` → `starting "wp42"` →
  `waiting for Windows` → `ready` in 25 s, then the program; already
  running: `ready` only; cold start with 0.0.20 tools: the update line at
  12 s, `ready` at 22 s; VM started by `seemlessctl vm run`: `failed vm:
  "wp42" is already running in another Seemless or seemlessctl`, exit 125,
  in 2 s. Seemless's main window stays in the background (not brought
  forward); nothing else opens.

## 3. Owner decisions (2026-12-14)

Asked as open questions with recommendations; answered by the owner on
2026-12-14, relayed by the coordinating session. Quotes are the owner's
words as relayed.

| # | Question | Decision |
|---|---|---|
| Q1 | FineWine needs a runner contract (format 3, `kind: runner`); change FineWine, and when? | **Yes, built in parallel**: "Yes, in parallel". FineWine gets format 3 `kind: runner` in its own repo alongside the Seemless side, so the contract is pinned first (§2A) and Seemless keeps a contract test (§2A.8) |
| Q2 | Files: install programs in the VM (A), share the Wine prefix's `drive_c` (B), or copy (C)? | **A**: programs are installed in the VM. B stays a possible later opt-in after S7, not planned |
| Q3 | May several prefixes use the same VM? | **Yes**, shared VMs allowed |
| Q4 | End the guest program when the runner is killed? | **Yes** (recommendation accepted): gracefully, forced after 10 s |
| Q5 | Zen or the desktop window? | **Zen with per-app hosts** (accepted); WacOS VMs use the desktop window |
| Q6 | FineWine program environment variables? | **Dropped with a log note** (accepted) |
| Q7 | Auto-start the VM, and afterwards? | **Auto-start it and leave it running** (accepted) |
| Q8 | How is the runner registered? | **A Settings toggle, off by default, plus `seemlessctl finewine install-runner`; never Steam** (accepted) |
| Q9 | Stable VM ids? | **Not yet** (accepted): the VM name is the target id |
| Q11 | (2026-12-15) For Steam games in the VM (S9 shape B): a generic runner `channel --name N` command, or S9's `seemless.steam` port plus `seemlessctl steam-run`? | **Generic channel**: "Generic channel (Recommended)". Additive contract change `channel.v1` (§2A.9), agreed by both sides; Seemless stays Steam-free; `steam-run` is not built |
| Q10 | (2026-12-15) Should Steam prefixes be able to choose the Seemless VM too? | **Yes**: "Yes, allow it". Runner runtimes stay out of Mac Steam's tool list and `steamRuntime()`; a Steam prefix on the runner lists the VM's programs, and its Wine side is kept untouched (§1.5). Steam couldn't start its game until Wine was chosen again; since Q11 it can, through `channel.v1` once the game is copied into the guest (§2A.9). No contract change for Q10 itself |

The once-provisional part, starting programs unelevated with Explorer as
the parent process from the elevated session agent, was proven on
'Windows 11' with agent 0.0.17 (§6); D18 is Decided in full.

## 4. Acceptance for the work package (WP6.9, two tracks)

The tracks run in parallel against §2A; neither waits for the other until
the joint check.

**Track S — Seemless** (this repo; agent step with the agent session):
1. Agent `process.v1` (§2.7), starting with the unelevated-launch check.
   Done when `seemlessctl agent launch --path 'C:\Windows\System32\cmd.exe'
   --arg /c --arg 'exit 7'` on 'Windows 11' prints started, then exit 7;
   Notepad started this way runs at medium integrity with Explorer as
   parent; terminate closes it.
2. kit + runner + CLI: the contract test (§2A.8) passes; `seemlessctl
   finewine install-runner --finewine-root <temp>` writes exactly §2A.1.
3. App: broker, Settings toggle (off by default). Done when, with no
   FineWine at all, running the bundled runner by hand
   (`seemless-finewine-runner launch --prefix <copy> --target 'Windows 11'
   --path 'C:\Windows\System32\notepad.exe'`) starts the stopped VM,
   Notepad appears as its own Mac app, closing it exits 0 with the final
   line, and SIGTERM to the runner closes Notepad in the guest (143).

**Track F — FineWine** (FineWine repo, its own session): format 3 reader
and checks (§2A.1), `runnerTarget`/`runnerKey` (§2A.2), the runner launch
path and the skips (§2.2), runtime picker and VM picker, offered for Steam
prefixes too since Q10 (2026-12-15). Done when FineWine's tests pass against a **stub runner** that
prints §2A.8's fixtures and exits with each §2A.5 status.

**Joint check** (both tracks done): on a Mac with that FineWine build and
'Windows 11' stopped, Settings ▸ General ▸ FineWine turned on: a FineWine
prefix with runtime "Seemless VM" and target 'Windows 11' lists the VM's
programs; clicking Notepad starts the VM, Notepad appears as its own Mac
app and FineWine shows the prefix running; closing Notepad ends the runner
with exit 0, the launch log has Seemless's lines and FineWine shows it
stopped; a program entry for `cmd.exe /c exit 7` ends with 7 and the result
file says 7; Force Shut Down ends a running program in the guest; two
prefixes on 'Windows 11' launch at the same time; Mac Steam's compatibility
tool list is unchanged.

## 5. Not done here

- (Design stage) No probe in a VM; the agent work later used 'Windows 11'
  (§6).
- FineWine was not started; behaviour of FineWine's UI with a runner
  runtime is inferred from source.
- The parent-process technique for unelevated launch is standard Win32 but
  not yet tried on the guest's elevated session agent; first task of the
  agent step.

## 6. Track S results (2026-12-14)

Built (uncommitted): agent `process.v1` (0.0.17), SeemlessKit
`GuestProcesses` and `SeemlessKit/FineWine/` (contract, registration,
broker, runner main), `seemless-finewine-runner` in
`Contents/Helpers`, `seemlessctl agent launch` and `seemlessctl finewine
install-runner|uninstall-runner|status|broker`, the app's runner host
(`app/Seemless/RunnerHost.swift`) and Settings ▸ General ▸ FineWine. No
contract change; FineWine's side (Track F) confirmed it needed none.

On 'Windows 11' (agent 0.0.17; output in STATUS):
- `seemlessctl agent launch … cmd.exe /c 'exit 7'` → exit 7; the same
  through the bundled runner → status 7, result file `exitCode: 7`.
- PowerShell launched this way: parent `explorer.exe`, Medium integrity,
  not an administrator. The first build left the process object with the
  elevated creator's DACL and High label, so the user could not end it;
  fixed by giving it the shell token's DACL, owner and label (docs/06).
- Packaged apps: activating from the elevated agent started Notepad
  elevated; now always through the unelevated helper. Notepad's activated
  process hands over to a second instance and exits, so package launches
  are followed by AppUserModelID (docs/06).
- Runner by hand, VM stopped, Seemless not running: the runner started
  Seemless (`--runner-broker`), which booted the VM, waited for the agent
  (about 4 minutes from cold, Windows sign-in included), entered Zen and
  launched Notepad by app key; `lsappinfo` listed a separate `notepad.exe`
  app. SIGTERM → `seemless: terminated`, status 143 in 1 s, no
  `notepad.exe` left in the guest, the Mac host app gone. Closing Notepad's
  window (from inside the guest, `CloseMainWindow`) → `seemless: exit 0`,
  status 0. A Notepad holding an unsaved document asks to save, so SIGTERM
  then ends forced after 10 s (137), as designed.
- `programs --icons <dir>`: 21 programs (the Apps filter), all with icons.
- The race found on the way: at boot Zen connects before the user's
  session agent, so `process.v1` arrives in a second Hello after sign-in;
  the app waits up to 90 s for it before calling the agent too old.

Contract test: `FineWineRunnerContractTests` (table in
`Fixtures/finewine-runner-v1/cases.json`, agent script `agent.json`), plus
SIGKILL → graceful `TerminateProcess` and `stop --force` → 137. It found two
runner bugs, fixed: usage errors lacked the `failed usage:` final line, and
a program's stderr without a final newline would have joined the final
line.

Not verified: anything by eye (Notepad's Mac window, the Settings toggle,
the quit dialog with FineWine programs running); `run-file` and `tool
settings` in a real VM (`run-file` finds the launch drive's letter with a
`cmd.exe` probe); the joint check with FineWine's build.

## 7. channel.v1 results (2026-12-15, WP6.9c)

Seemless side of §2A.9, on VM `wp42` (Windows 11 ARM64, build 26300,
4 vCPUs), with `seemlessctl finewine broker --root build/wp42/root` in place
of the app and `seemless-finewine-runner --root …`. The guest end was an
unelevated PowerShell (Medium integrity, Explorer as parent, started by
`launch`) echoing through `CreateFile`/`ReadFile`/`WriteFile` on
`\\.\Global\app.seemless.chan.probe`.

- **Agent 0.0.19 (before):** hot-add worked, but the guest program got
  error 5 for every access mask, 0 included: vioserial's device ACL. That
  is why agent 0.0.20 adds `PrepareChannel` (§2A.9 "Guest access").
- **Agent 0.0.20:**
  - First `channel` call: 2.07 s, VM running (agent connect, hot-add,
    `PrepareChannel`). Second call: the same JSON.
  - The guest opened the port at once.
  - Its first write failed 218 times with error 554 (no Mac client) until
    the Mac client connected 15 s later; then it went through.
  - Round trips, 2000 each, Mac client in Python, all bytes equal:
    16 B p50 102 µs, p99 392 µs, max 1.06 ms; 4 KiB p50 89 µs, p99 227 µs,
    max 430 µs (S9 E5 measured 94/527 and 86/175 µs elevated).
- **Restart in the same QEMU** (`seemlessctl vm restart`, same QEMU pid):
  - the socket stayed;
  - an unelevated open then failed with error 5;
  - after one more `channel` it worked.
- **VM stop:** the channel sockets were gone.
- **Through the app** (`build/app/Seemless.app`, its bundled runner,
  Seemless not running, wp42 stopped): `channel` started Seemless and wp42
  and answered in 14 s. The same echo through the app's broker:
  16 B p50 97.8 µs, p99 374 µs; 4 KiB p50 94.5 µs, p99 238 µs; all bytes
  equal.
- **FineWine end to end (S9 session, owner's OK, wp42, through
  `seemlessctl finewine broker`):**
  - `channel` took 0.5 s per call on a running VM.
  - `fwsteam.exe --install` got steamclient64.dll (2.47 MB) in about 1 s
    over `files`, and `--receive` copied the stand-in game.
  - Over `steam`, with fwsteam-proxy and a fake Mac Steam, the x64
    stand-in game ran in the ARM64 guest: 26/26 checks, 38 calls, 0
    refused. The proxy ended with the game.
  - Found on the way: a PowerShell `-EncodedCommand` bootstrap runs into
    the 4096-byte `--arg` cap (§2A.4), and the test broker has no
    `run-file`, so the app path still needs `run-file` for FineWine's guest
    files.

Real QEMU without Windows (`GuestChannelsIntegrationTests`, firmware only):
- the port is under `/machine/peripheral` with the right `name`;
- the socket is mode 0600;
- the same name adds nothing, and the fifth name gives `limit(4)`;
- a reset keeps all four, while a stop and cold start has none;
- one client is served, one more waits, a third is refused;
- a quarantined VM with Files off is refused.
