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
  prefix. Steam itself still never gets the runner: it is not in Mac
  Steam's compatibility tool list, `steamRuntime()` never returns it, and a
  Steam run of a game whose prefix is on the runner is refused with a
  message before anything is changed. The prefix's Wine side (`drive_c`,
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
an existing Steam prefix may choose the VM runner in FineWine; while it does,
its programs come from the VM and Steam can't start the game in it (refused,
with a message), so this is still not S9's Steam-in-VM path. If S9 is resumed later, its `steam-run` proxy could reuse this
runner's broker and `process.v1` (its "launch with an exit event" is the
same thing), but that is S9's decision, not this work package's.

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
   launch argument `--runner-broker` (no window brought forward) and retries
   for 30 s.
2. The broker resolves the VM: stopped → start it exported (the app's normal
   start: agent link, Zen); paused → resume; starting → wait for the agent
   (Windows sign-in can take a minute; progress lines go to stderr). Zen is
   entered if the VM isn't in Zen already (WacOS VMs stay in the desktop
   window, as the Programs grid does).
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
- **Job object per launch** (`JOB_OBJECT_LIMIT_BREAKAWAY_OK` off, completion
  port for "job empty"); `WAIT_TREE` ends on `JOB_OBJECT_MSG_ACTIVE_PROCESS_ZERO`.
  Processes started through COM/DDE by another process escape the job; that
  is accepted and documented.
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
  `seemless: starting VM 'Windows 11'`, notes, and for run commands one final
  line, §2A.5). For run commands the program's stderr bytes are passed
  through too. FineWine writes stdout and stderr into the launch log (as
  today, one file) and never parses stderr.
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
- SIGKILL: Seemless notices the runner is gone and ends the launch the same
  way (graceful, forced after 10 s), so the guest program never outlives a
  runner FineWine thinks has ended (Q4).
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
grace expiry → 137, SIGKILL → the mock sees `TerminateProcess`; 127 for
each validation rule; and that the runner reads no environment variable
(it is run with a poisoned environment and must behave the same). The same
fixtures are what the FineWine side's tests can use (MIT data, usable in a
GPL repo). `install-runner` output is checked against §2A.1 by its own
test.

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
| Q10 | (2026-12-15) Should Steam prefixes be able to choose the Seemless VM too? | **Yes**: "Yes, allow it". Runner runtimes stay out of Mac Steam's tool list and `steamRuntime()`; a Steam prefix on the runner lists the VM's programs, Steam can't start its game until Wine is chosen again, and its Wine side is kept untouched (§1.5). No contract change |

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
