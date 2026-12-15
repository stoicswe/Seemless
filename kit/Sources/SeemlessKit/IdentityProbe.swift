import Foundation

/// `seemlessctl vm probe-identity`: what Windows reports about its hardware
/// (docs/spikes/vm-identity.md, "Present as a physical PC"). Same route as
/// `bench d3d12` (no agent needed): a FAT32 disk with a PowerShell script,
/// typed into cmd over QMP; the script writes `OUTPUT.TXT` and powers off.
/// Read-only in the guest: it queries WMI, PnP, services, the registry and
/// the raw firmware tables, and changes nothing.
public enum IdentityProbe {
    public static let scriptName = "PROBE.PS1"
    public static let outputName = "OUTPUT.TXT"

    /// Typed into the cmd window: runs the script from whichever drive has it.
    public static var launchLine: String {
        "for %d in (D E F G H I J K L M N) do @if exist %d:\\\(scriptName) powershell -NoProfile -ExecutionPolicy Bypass -File %d:\\\(scriptName)"
    }

    public static func diskFiles() -> [FAT32Image.File] {
        [FAT32Image.File(name: scriptName, contents: Data(script.replacingOccurrences(of: "\n", with: "\r\n").utf8))]
    }

    /// Strings that give a VM away, searched in the output (`findings`).
    public static let markers = ["QEMU", "BOCHS", "BXPC", "Red Hat", "VirtIO", "Virtual", "Seemless", "SEEMLESS", "EDK", "virt-"]

    /// Output lines that contain a marker, for the before/after summary.
    public static func findings(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).map(String.init).filter { line in
            markers.contains { line.localizedCaseInsensitiveContains($0) }
                && !notMarkers.contains { line.localizedCaseInsensitiveContains($0) }
        }
    }

    /// Lines that contain a marker word without naming a VM.
    static let notMarkers = ["Virtual Memory", "Virtualization-based security", "== "]

    /// Runs the probe in a stopped VM over `driver` and returns the output.
    public static func run(_ driver: some D3D12BenchGuestDriver, timeout: Duration,
                           log: @Sendable (String) -> Void) async throws -> String {
        try await driver.prepareDisk(diskFiles())
        log("starting the VM")
        try await driver.start(environment: [:])
        do {
            log("waiting for the guest desktop")
            try await driver.waitForDesktop()
            log("running the probe in the guest")
            try await driver.launch(launchLine)
            _ = try await driver.waitForPowerOff(timeout: timeout)
            guard let data = try await driver.readDisk(outputName) else {
                throw D3D12BenchRun.Failure.noOutput(exit: nil)
            }
            var text = String(decoding: data, as: UTF8.self)
            if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
            return text.replacingOccurrences(of: "\r\n", with: "\n")
        } catch {
            await driver.abort()
            throw error
        }
    }

    /// The guest script (Windows PowerShell 5.1).
    public static let script = #"""
    $ErrorActionPreference = 'Continue'
    $out = Join-Path $PSScriptRoot 'OUTPUT.TXT'
    function Section($t) { ''; "== $t" }
    Add-Type -TypeDefinition @'
    using System; using System.Runtime.InteropServices;
    public static class SlFw {
      [DllImport("kernel32.dll")] static extern uint EnumSystemFirmwareTables(uint p, byte[] b, uint n);
      [DllImport("kernel32.dll")] static extern uint GetSystemFirmwareTable(uint p, uint id, byte[] b, uint n);
      public static byte[] Get(uint p, uint id) { uint n = GetSystemFirmwareTable(p, id, null, 0); var b = new byte[n]; GetSystemFirmwareTable(p, id, b, n); return b; }
      public static byte[] List(uint p) { uint n = EnumSystemFirmwareTables(p, null, 0); var b = new byte[n]; EnumSystemFirmwareTables(p, b, n); return b; }
    }
    '@
    & {
      Section 'Win32_ComputerSystem'
      Get-CimInstance Win32_ComputerSystem | Format-List Manufacturer, Model, SystemFamily, SystemSKUNumber, HypervisorPresent
      Section 'Win32_ComputerSystemProduct'
      Get-CimInstance Win32_ComputerSystemProduct | Format-List Vendor, Name, Version, IdentifyingNumber, UUID
      Section 'Win32_BIOS'
      Get-CimInstance Win32_BIOS | Format-List Manufacturer, SMBIOSBIOSVersion, Version, BIOSVersion, ReleaseDate, SerialNumber, SMBIOSMajorVersion, SMBIOSMinorVersion, SystemBiosMajorVersion, SystemBiosMinorVersion, EmbeddedControllerMajorVersion
      Section 'Win32_BaseBoard'
      Get-CimInstance Win32_BaseBoard | Format-List Manufacturer, Product, Version, SerialNumber
      Section 'Win32_SystemEnclosure'
      Get-CimInstance Win32_SystemEnclosure | Format-List Manufacturer, ChassisTypes, Version, SerialNumber, SMBIOSAssetTag
      Section 'Win32_Processor'
      Get-CimInstance Win32_Processor | Format-List Name, Manufacturer, Description
      Section 'Win32_PhysicalMemory'
      Get-CimInstance Win32_PhysicalMemory | Format-List Manufacturer, BankLabel, DeviceLocator, PartNumber
      Section 'Win32_DiskDrive'
      Get-CimInstance Win32_DiskDrive | Format-List Model, SerialNumber, FirmwareRevision, PNPDeviceID
      Section 'Get-PhysicalDisk'
      Get-PhysicalDisk | Format-List FriendlyName, Model, SerialNumber, FirmwareVersion, BusType
      Section 'Network adapters'
      Get-CimInstance Win32_NetworkAdapter -Filter 'PhysicalAdapter=True' | Format-List Name, Manufacturer, MACAddress, PNPDeviceID
      Section 'Win32_VideoController'
      Get-CimInstance Win32_VideoController | Format-List Name, AdapterCompatibility, PNPDeviceID
      Section 'Monitors (WmiMonitorID)'
      Get-CimInstance -Namespace root\wmi WmiMonitorID -ErrorAction SilentlyContinue | ForEach-Object {
        'Manufacturer=' + (-join [char[]]($_.ManufacturerName -ne 0)) + ' Name=' + (-join [char[]]($_.UserFriendlyName -ne 0)) + ' Product=' + (-join [char[]]($_.ProductCodeID -ne 0))
      }
      Get-CimInstance Win32_DesktopMonitor | Format-List Name, MonitorManufacturer, PNPDeviceID
      Section 'Display, monitor and TPM devices'
      Get-PnpDevice -PresentOnly -Class Display, Monitor, SecurityDevices -ErrorAction SilentlyContinue |
        Format-Table -AutoSize Class, FriendlyName, Manufacturer, InstanceId | Out-String -Width 300
      Section 'TPM (tpmtool)'
      tpmtool getdeviceinformation
      Section 'Registry: HARDWARE\DESCRIPTION\System'
      Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System\BIOS' | Format-List SystemManufacturer, SystemProductName, SystemFamily, SystemSKU, SystemVersion, BIOSVendor, BIOSVersion, BIOSReleaseDate, BaseBoardManufacturer, BaseBoardProduct
      Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0' | Format-List ProcessorNameString, VendorIdentifier, Identifier
      Get-ItemProperty 'HKLM:\HARDWARE\DESCRIPTION\System' | Format-List SystemBiosVersion, SystemBiosDate, VideoBiosVersion
      Section 'ACPI table headers'
      $acpi = 0x41435049
      $ids = [SlFw]::List($acpi)
      $sigs = @(for ($i = 0; $i -lt $ids.Length; $i += 4) { [BitConverter]::ToUInt32($ids, $i) }) + @(0x54445344)
      foreach ($sig in $sigs) {
        $t = [SlFw]::Get($acpi, $sig)
        if ($t.Length -ge 36) {
          $a = [Text.Encoding]::ASCII
          '{0} oem="{1}" table="{2}" creator="{3}"' -f $a.GetString($t, 0, 4), $a.GetString($t, 10, 6), $a.GetString($t, 16, 8), $a.GetString($t, 28, 4)
        }
      }
      $f = [SlFw]::Get($acpi, 0x50434146)
      if ($f.Length -ge 131) { 'FADT ARM boot flags = 0x{0:X4} (PSCI over {1})' -f [BitConverter]::ToUInt16($f, 129), $(if ([BitConverter]::ToUInt16($f, 129) -band 2) { 'HVC' } else { 'SMC' }) }
      if ($f.Length -ge 276) { 'FADT hypervisor vendor = "{0}"' -f ([Text.Encoding]::ASCII.GetString($f, 268, 8).TrimEnd([char]0)) }
      Section 'Raw SMBIOS (type 0 and 3 bytes)'
      $r = [SlFw]::Get(0x52534D42, 0)
      $p = 8
      while ($p + 4 -le $r.Length) {
        $type = $r[$p]; $len = $r[$p + 1]
        if ($type -eq 0) { 'type 0: characteristics ext byte 2 = 0x{0:X2} (VM bit 0x10 {1})' -f $r[$p + 0x13], $(if ($r[$p + 0x13] -band 0x10) { 'SET' } else { 'clear' }) }
        if ($type -eq 3) { 'type 3: chassis type = 0x{0:X2}' -f $r[$p + 5] }
        if ($type -eq 127) { break }
        $q = $p + $len
        while ($q + 1 -lt $r.Length -and -not ($r[$q] -eq 0 -and $r[$q + 1] -eq 0)) { $q++ }
        $p = $q + 2
      }
      Section 'PnP devices with VM names'
      Get-PnpDevice -PresentOnly | Where-Object { "$($_.FriendlyName) $($_.Manufacturer) $($_.InstanceId)" -match 'QEMU|Red Hat|VirtIO|BOCHS|BXPC|Seemless|VEN_1AF4|VEN_1B36|VID_0627|VID_46F4' } |
        Format-Table -AutoSize FriendlyName, Manufacturer, InstanceId | Out-String -Width 300
      Section 'Services with VM names'
      Get-Service | Where-Object { $_.Name -match 'seemless|vio|netkvm|qemu|balloon' -or $_.DisplayName -match 'Seemless|VirtIO|QEMU|Red Hat' } |
        Format-Table -AutoSize Name, DisplayName, Status | Out-String -Width 300
      Section 'Software keys'
      'HKLM\SOFTWARE\Seemless exists: ' + (Test-Path 'HKLM:\SOFTWARE\Seemless')
      'Program Files\Seemless exists: ' + (Test-Path "$env:ProgramFiles\Seemless")
      Section 'Volumes'
      Get-Volume | Where-Object DriveLetter | Format-Table -AutoSize DriveLetter, FileSystemLabel, FileSystem | Out-String -Width 200
      Section 'systeminfo'
      systeminfo
    } *>&1 | Out-File -FilePath $out -Encoding utf8 -Width 300
    shutdown /s /t 3 /f
    """#
}
