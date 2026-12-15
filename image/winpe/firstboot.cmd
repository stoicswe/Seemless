@echo off
rem ==========================================================================
rem Seemless first boot (docs/03 stage 6). Runs as SYSTEM from SetupComplete.cmd.
rem
rem Records success on the payload disk and shuts down, so the host knows the
rem install has finished. Later stages (seal) are added here as they are
rem built. Microsoft runtimes (WebView2, VC++ ARM64/x64, DirectX; Q7) are not
rem installed here: the image build has no network and shuts down right
rem after. The agent service this script installs downloads them from
rem Microsoft at every start until they are there (svc/src/runtimes.rs).
rem
rem S4 (build 26300): this runs BEFORE OOBE. It must not delete
rem Panther\unattend.xml: OOBE still needs it for auto-logon. A SYSTEM task
rem registered by setup-account.ps1 deletes it at the first logon.
rem
rem The user account is created HERE (setup-account.ps1), not by OOBE: OOBE
rem on build 26300 ignored the answer file's Administrators group.
rem ==========================================================================
setlocal EnableExtensions
set "P="
for %%d in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do (
  if not defined P if exist "%%d:\seemless\SEEMLESS.MARK" set "P=%%d:"
)

rem The local administrator account. Without it the VM is unusable, so a
rem failure is reported as the build result instead of FIRSTBOOT_OK.
rem It reads the payload disk's answer file: Setup rewrites the passwords in
rem its cached Panther copy.
set "ACCOUNT_OK="
echo creating account
if not defined P (
  echo setup-account skipped: payload disk not found
) else (
  powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%ProgramData%\Seemless\setup-account.ps1" -AnswerFile "%P%\seemless\unattend.xml"
  if errorlevel 1 (echo setup-account failed) else set "ACCOUNT_OK=1"
)

rem Fast Startup off (docs/spikes/S6b-hibernate-resume-crash.md). With it on,
rem every "shut down" (the ACPI power button that `vm stop` presses, Start >
rem Shut down) is a hibernate, and the next start is a resume. Resume crashed
rem Windows on HVF (bugcheck 0x1E reading ERRIDR_EL1, fixed by
rem patches/qemu/0002) and with viogpu3d it does not restore the display. A
rem resume also breaks after `vm set` changes CPUs, memory or devices. So
rem shutdown must be a real shutdown.
set "FASTSTARTUP_OK="
echo disabling fast startup
reg add "HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Power" /v HiberbootEnabled /t REG_DWORD /d 0 /f
if errorlevel 1 (echo fast startup: reg add failed) else set "FASTSTARTUP_OK=1"

rem The guest never sleeps (owner, 2026-12-14: power is the host's job).
rem Sleep, hibernate, hybrid sleep, unattended sleep, display off/dim
rem (also on the lock screen), disk off, PCIe ASPM and USB selective
rem suspend all off on AC and DC, and hibernation off (removes
rem hiberfil.sys; S6b found guest hibernate broken with viogpu3d anyway).
rem The agent service re-applies the same plan at every start
rem (guest/agent/crates/svc/src/power.rs), since updates can reset it; keep
rem the two lists the same. Not fatal: the service fixes what this misses.
echo power: never sleep
powercfg /change standby-timeout-ac 0
powercfg /change standby-timeout-dc 0
powercfg /change hibernate-timeout-ac 0
powercfg /change hibernate-timeout-dc 0
powercfg /change monitor-timeout-ac 0
powercfg /change monitor-timeout-dc 0
powercfg /change disk-timeout-ac 0
powercfg /change disk-timeout-dc 0
for %%s in ("SUB_SLEEP HYBRIDSLEEP" "SUB_SLEEP UNATTENDSLEEP" "SUB_VIDEO VIDEODIM" "SUB_VIDEO VIDEOCONLOCK" "SUB_PCIEXPRESS ASPM" "2a737441-1930-4402-8d77-b2bebba308a3 48e6b7a6-50f5-4782-a5d4-53bb8f07e226") do (
  powercfg /setacvalueindex SCHEME_CURRENT %%~s 0
  powercfg /setdcvalueindex SCHEME_CURRENT %%~s 0
)
powercfg /setactive SCHEME_CURRENT
powercfg /hibernate off
echo power exit %ERRORLEVEL%

rem "Open in Seemless" launcher (image/guest): logon task for every user.
echo registering launcher
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%ProgramData%\Seemless\register-launcher.ps1" -Source "%ProgramData%\Seemless"
echo register-launcher exit %ERRORLEVEL%

rem Experimental WacOS shell (docs/03 "Optional: WacOS"): a logon task that
rem downloads the pinned official release once the network is on and runs
rem its own installer for the user. Not fatal: Windows works without it.
if exist "%ProgramData%\Seemless\wacos\install-wacos.ps1" (
  echo registering WacOS install task
  powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%ProgramData%\Seemless\wacos\install-wacos.ps1" -Register
  echo register WacOS exit %ERRORLEVEL%
)

rem Guest agent service (docs/06). apply.cmd copied the agent folder (image
rem build --agent) to Program Files\Seemless; install.cmd registers the
rem SeemlessAgent service, which starts on every boot from now on.
set "AGENT_OK=1"
if exist "%ProgramFiles%\Seemless\install.cmd" (
  echo installing agent service
  call "%ProgramFiles%\Seemless\install.cmd"
  if errorlevel 1 (echo agent install failed& set "AGENT_OK=")
)

if defined P (
  set "R=%P%\seemless\result"
  ver > "%P%\seemless\result\firstboot.txt"
  echo %DATE% %TIME% >> "%P%\seemless\result\firstboot.txt"
  copy /y "%WINDIR%\Setup\Scripts\firstboot.log" "%P%\seemless\result\" >nul 2>&1
  copy /y "%WINDIR%\Panther\setupact.log" "%P%\seemless\result\" >nul 2>&1
  if not defined ACCOUNT_OK (
    echo ERROR account setup-account.ps1 failed, see firstboot.log> "%P%\seemless\result\status.txt"
  ) else if not defined FASTSTARTUP_OK (
    echo ERROR faststartup HiberbootEnabled not set, see firstboot.log> "%P%\seemless\result\status.txt"
  ) else if not defined AGENT_OK (
    echo ERROR agent install.cmd failed, see firstboot.log> "%P%\seemless\result\status.txt"
  ) else (
    echo FIRSTBOOT_OK> "%P%\seemless\result\status.txt"
  )
)

shutdown /s /t 5 /c "Seemless: first boot finished"
