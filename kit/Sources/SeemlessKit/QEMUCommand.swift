import Foundation

/// Where the host-stack binaries live: `build/prefix` in development, or
/// inside a release `Seemless.app` (WP8.1, `scripts/package-release.sh`).
///
/// App bundle layout (`prefix` is `Seemless.app/Contents`):
/// ```
/// Contents/Helpers/    qemu-system-aarch64, qemu-img, swtpm, virgl_render_server, seemlessctl
/// Contents/Frameworks/ every dylib (rpath @executable_path/../Frameworks, @loader_path)
/// Contents/Resources/qemu/  firmware and QEMU data files (passed with -L)
/// ```
public struct HostStack: Sendable, Equatable {
    public enum Layout: String, Sendable, Equatable {
        /// `scripts/build-deps.sh` output: `bin/`, `lib/`, `share/qemu/`.
        case prefix
        /// A self-contained app bundle; `prefix` is its `Contents` directory.
        case appBundle
    }

    public var prefix: URL
    public var layout: Layout

    public init(prefix: URL, layout: Layout = .prefix) {
        self.prefix = prefix
        self.layout = layout
    }

    /// The stack inside an app bundle (`Seemless.app`).
    public static func appBundle(_ bundle: URL) -> HostStack {
        HostStack(prefix: bundle.appending(path: "Contents"), layout: .appBundle)
    }

    public var binDirectory: URL {
        prefix.appending(path: layout == .prefix ? "bin" : "Helpers")
    }
    public var qemu: URL { binDirectory.appending(path: "qemu-system-aarch64") }
    public var qemuImg: URL { binDirectory.appending(path: "qemu-img") }
    public var swtpm: URL { binDirectory.appending(path: "swtpm") }
    /// virglrenderer's render server. The prefix build has its path compiled
    /// in; the bundle passes it as `RENDER_SERVER_EXEC_PATH`.
    public var renderServer: URL {
        layout == .prefix ? prefix.appending(path: "libexec/virgl_render_server")
                          : binDirectory.appending(path: "virgl_render_server")
    }
    /// QEMU's data directory (firmware, option ROMs, keymaps).
    public var dataDirectory: URL {
        prefix.appending(path: layout == .prefix ? "share/qemu" : "Resources/qemu")
    }
    public var firmwareCode: URL { dataDirectory.appending(path: "edk2-aarch64-code.fd") }
    public var libDirectory: URL {
        prefix.appending(path: layout == .prefix ? "lib" : "Frameworks")
    }
    public var angleLibDirectory: URL {
        layout == .prefix ? prefix.appending(path: "ANGLE.xcarchive/Products/usr/local/lib")
                          : libDirectory
    }
    /// DXMT's umbrella (D3c, WP7.10; `build-deps.sh dxmt`): D3D11, DXGI and
    /// D3D12 on Metal in one dylib. Apple's Metal Shader Converter, when
    /// present, sits next to it (the bundle) or in /usr/local/lib.
    public var dxmtLibrary: URL { libDirectory.appending(path: "libdxmt-native.dylib") }
    /// vkd3d-proton built for macOS on MoltenVK (WP7.5, `build-deps.sh vkd3d`):
    /// the fallback D3D12 library. It finds its d3d12core and
    /// `libMoltenVK.dylib` next to itself.
    public var vkd3dLibrary: URL { libDirectory.appending(path: "libvkd3d-proton-d3d12.dylib") }

    /// Mesa's KosmicKrisp Vulkan driver (WP7.11, `build-deps.sh kosmickrisp`).
    public var kosmickrispLibrary: URL { libDirectory.appending(path: "libvulkan_kosmickrisp.dylib") }
    /// MoltenVK built from source (`build-deps.sh moltenvk`).
    public var moltenvkLibrary: URL { libDirectory.appending(path: "libMoltenVK.dylib") }

    /// The Vulkan driver Venus loads for a VM's setting (D22).
    public func vulkanLibrary(for driver: VMConfig.VulkanDriver) -> URL {
        driver == .kosmickrisp ? kosmickrispLibrary : moltenvkLibrary
    }

    /// The D3D12 library Neptune loads for a VM's setting.
    public func d3d12Library(for implementation: VMConfig.D3D12Implementation) -> URL {
        implementation == .dxmt ? dxmtLibrary : vkd3dLibrary
    }

    /// Finds the stack, in this order:
    /// 1. `explicit` (a prefix-layout directory: `seemlessctl --prefix`);
    /// 2. the app bundle containing the running executable (the app in
    ///    `Contents/MacOS`, or `seemlessctl` in `Contents/Helpers`);
    /// 3. `build/prefix` in the repository containing the running executable
    ///    or the current directory (development).
    /// Never reads the environment (docs/01 D17).
    public static func locate(explicit: URL? = nil,
                              executable: URL? = nil,
                              currentDirectory: URL? = nil) -> HostStack? {
        if let explicit {
            return HostStack(prefix: explicit)
        }
        let exeDir = (executable ?? URL(filePath: CommandLine.arguments.first ?? ""))
            .resolvingSymlinksInPath().deletingLastPathComponent()
        if let bundled = enclosingAppBundle(of: exeDir) {
            return bundled
        }
        let starts = [
            exeDir,
            currentDirectory ?? URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory),
        ]
        for start in starts {
            var dir = start
            for _ in 0..<8 {
                let candidate = HostStack(prefix: dir.appending(path: "build/prefix", directoryHint: .isDirectory))
                if FileManager.default.isExecutableFile(atPath: candidate.qemu.path(percentEncoded: false)) {
                    return candidate
                }
                dir.deleteLastPathComponent()
            }
        }
        return nil
    }

    /// The bundled stack when `directory` is `X.app/Contents/MacOS` or
    /// `X.app/Contents/Helpers` and that bundle carries QEMU.
    static func enclosingAppBundle(of directory: URL) -> HostStack? {
        let contents = directory.deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents",
              contents.deletingLastPathComponent().pathExtension == "app" else { return nil }
        let candidate = HostStack(prefix: contents, layout: .appBundle)
        return FileManager.default.isExecutableFile(atPath: candidate.qemu.path(percentEncoded: false)) ? candidate : nil
    }

    /// Missing files, as paths. Empty when the stack is usable.
    public func missingFiles() -> [String] {
        [qemu, qemuImg, swtpm, firmwareCode]
            .map { $0.path(percentEncoded: false) }
            .filter { !FileManager.default.fileExists(atPath: $0) }
    }
}

/// A removable drive attached as USB mass storage (Windows media, the setup
/// payload, guest tools). Windows' inbox USB storage driver works in WinPE.
public struct RemovableDrive: Sendable, Equatable {
    public var id: String
    public var file: URL
    public var isCDROM: Bool

    public init(id: String, file: URL, isCDROM: Bool = true) {
        self.id = id
        self.file = file
        self.isCDROM = isCDROM
    }
}

/// Per-launch choices that are not part of the persisted config.
public struct LaunchOptions: Sendable, Equatable {
    public enum Display: Sendable, Equatable {
        /// No display. Uses the non-GL GPU device, because virtio-gpu-gl
        /// refuses to start without a GL display (S1). For tests and
        /// headless image builds.
        case headless
        /// QEMU's own Cocoa window with GL via ANGLE/Metal. Bring-up mode
        /// until the app's display path exists (S3).
        case cocoaWindow
        /// No window: scanouts are exported as IOSurfaces by our `ui/seemless`
        /// backend (patches/qemu/0001, docs/04) for `DisplayClient`
        /// (`seemlessctl screenshot`, later the app's renderer, WP3.2).
        case exported
    }

    public var display: Display
    /// Removable media, in boot-priority order.
    public var removableDrives: [RemovableDrive]
    /// Start with vCPUs paused (`-S`); the caller sends `cont` over QMP.
    public var startPaused: Bool
    /// File that receives the guest's first serial port (WinPE progress, docs/03).
    public var serialLog: URL?
    /// Keys pressed for the first seconds after the vCPUs start (see `BootKeys`).
    public var bootKeys: BootKeys?
    /// Variables for the QEMU process that win over the launcher's own
    /// (`QEMUCommand.environment`), e.g. another `NPT_D3D12_LIBRARY_PATH` or
    /// `VKD3D_SHADER_CACHE_PATH` for `seemlessctl bench d3d12` (WP7.10c).
    public var environmentOverrides: [String: String]
    /// The virtual monitor's preferred mode at start (virtio-gpu `xres`/
    /// `yres`, QEMU's default 1280×800 when nil): the VM's resolution
    /// setting resolved against the Mac's displays
    /// (`VMManager.initialDisplay`; docs/05 "Monitor resolution").
    public var initialDisplay: GuestDisplayTarget?

    public init(
        display: Display = .cocoaWindow,
        removableDrives: [RemovableDrive] = [],
        startPaused: Bool = true,
        serialLog: URL? = nil,
        bootKeys: BootKeys? = nil,
        environmentOverrides: [String: String] = [:],
        initialDisplay: GuestDisplayTarget? = nil
    ) {
        self.display = display
        self.removableDrives = removableDrives
        self.startPaused = startPaused
        self.serialLog = serialLog
        self.bootKeys = bootKeys
        self.environmentOverrides = environmentOverrides
        self.initialDisplay = initialDisplay
    }
}

/// Socket and state files for one launch. Paths are kept short because
/// `sun_path` is limited to 104 bytes (docs/02).
public struct RunPaths: Sendable, Equatable {
    public var directory: URL

    public init(directory: URL) { self.directory = directory }

    /// QMP for the process that owns the VM (`VMProcess`).
    public var qmpSocket: URL { directory.appending(path: "qmp.sock") }
    /// Second QMP monitor for other controllers (`VMRemote`, a second
    /// `seemlessctl`). QEMU serves one client per monitor, so the owner's
    /// connection would otherwise lock everyone else out.
    public var controlSocket: URL { directory.appending(path: "ctl.sock") }
    public var agentSocket: URL { directory.appending(path: "agent.sock") }
    public var bulkSocket: URL { directory.appending(path: "bulk.sock") }
    public var swtpmSocket: URL { directory.appending(path: "swtpm.sock") }
    public var qemuLog: URL { directory.appending(path: "qemu.log") }
    public var swtpmLog: URL { directory.appending(path: "swtpm.log") }
    /// "connected" or "disconnected": the virtual network cable on this run
    /// (`NetworkLink`). Missing means connected.
    public var networkLink: URL { directory.appending(path: "network-link") }

    public var sockets: [URL] { [qmpSocket, controlSocket, agentSocket, bulkSocket, swtpmSocket] }
    /// SMBIOS tables written for "Present as a physical PC"
    /// (`QEMUCommand.supportFiles`).
    public var smbiosType0: URL { directory.appending(path: "smbios-type0.bin") }
    public var smbiosType3: URL { directory.appending(path: "smbios-type3.bin") }
}

/// Optional abilities of the QEMU binary, found by asking it
/// (`HostStack.qemuFeatures`). Lets kit use a patch's options only where the
/// stack carries the patch.
public struct QEMUFeatures: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    /// `nvme,model=…,firmware-rev=…` (patches/qemu/0004).
    public static let nvmeModel = QEMUFeatures(rawValue: 1 << 0)
    /// `virt,x-hypervisor-vendor-id=…`: the FADT's Hypervisor Vendor
    /// Identity, which Windows on arm64 reads as "a hypervisor is present"
    /// (patches/qemu/0005).
    public static let hypervisorVendorID = QEMUFeatures(rawValue: 1 << 1)

    /// Parses `qemu-system-aarch64 -device nvme,help`.
    public static func parse(nvmeHelp: String) -> QEMUFeatures {
        nvmeHelp.contains("  model=") && nvmeHelp.contains("  firmware-rev=") ? .nvmeModel : []
    }

    /// Parses `qemu-system-aarch64 -machine virt,help`.
    public static func parse(machineHelp: String) -> QEMUFeatures {
        machineHelp.contains("  x-hypervisor-vendor-id=") ? .hypervisorVendorID : []
    }
}

extension HostStack {
    nonisolated(unsafe) private static var featureCache: [String: QEMUFeatures] = [:]
    private static let featureLock = NSLock()

    /// What this stack's QEMU supports beyond the pinned upstream, asked
    /// once per binary (path and modification date) and cached.
    public var qemuFeatures: QEMUFeatures {
        let path = qemu.path(percentEncoded: false)
        let date = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        let key = "\(path)@\(date)"
        Self.featureLock.lock()
        if let cached = Self.featureCache[key] { Self.featureLock.unlock(); return cached }
        Self.featureLock.unlock()
        let features = QEMUFeatures.parse(nvmeHelp: helpOutput(["-device", "nvme,help"]))
            .union(QEMUFeatures.parse(machineHelp: helpOutput(["-machine", "virt,help"])))
        Self.featureLock.lock()
        Self.featureCache[key] = features
        Self.featureLock.unlock()
        return features
    }

    private func helpOutput(_ arguments: [String]) -> String {
        let p = Process()
        p.executableURL = qemu
        p.arguments = arguments
        p.environment = QEMUCommand.processEnvironment(inherited: ProcessInfo.processInfo.environment, additions: [:])
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Files that belong to one VM on disk (docs/02 storage layout).
public struct VMFiles: Sendable, Equatable {
    public var directory: URL

    public init(directory: URL) { self.directory = directory }

    public var config: URL { directory.appending(path: "config.json") }
    public var systemDisk: URL { directory.appending(path: "system.qcow2") }
    public var efiVars: URL { directory.appending(path: "efi_vars.fd") }
    public var tpmState: URL { directory.appending(path: "tpm", directoryHint: .isDirectory) }
    public var logs: URL { directory.appending(path: "logs", directoryHint: .isDirectory) }
    /// vkd3d-proton's pipeline cache (WP7.5). Without it vkd3d-proton writes
    /// `vkd3d-proton.cache` into QEMU's working directory.
    public var shaderCache: URL { directory.appending(path: "shader-cache", directoryHint: .isDirectory) }
    /// Present while a VM process is running; see `RunningVM`.
    public var runningRecord: URL { directory.appending(path: "running.json") }
}

/// Builds the QEMU argument list and environment. This is the single place
/// that encodes docs/02's "Baseline command line"; `QEMUCommandTests` pins it.
public struct QEMUCommand: Sendable {
    public var config: VMConfig
    public var stack: HostStack
    public var files: VMFiles
    public var run: RunPaths
    public var options: LaunchOptions
    /// What the QEMU binary supports beyond upstream (`HostStack.qemuFeatures`).
    public var features: QEMUFeatures
    /// The Mac's hardware, for the hardware identity (the SMBIOS processor
    /// in every profile, everything in the `mac` profile).
    public var host: HostHardware

    public init(config: VMConfig, stack: HostStack, files: VMFiles, run: RunPaths, options: LaunchOptions,
                features: QEMUFeatures = [], host: HostHardware = .current) {
        self.config = config
        self.stack = stack
        self.files = files
        self.run = run
        self.options = options
        self.features = features
        self.host = host
    }

    /// The hardware identity: always this Mac (D21, `HardwareIdentity`).
    public var identity: HardwareIdentity.Values {
        config.hardwareIdentity.values(host: host, macAddress: config.macAddress)
    }

    /// Files QEMU reads that the launcher writes into the run directory
    /// first (`VMProcess`): the SMBIOS tables QEMU's options cannot express.
    public var supportFiles: [(url: URL, contents: Data)] {
        let v = identity
        return [
            (run.smbiosType0, SMBIOSBlob.type0(vendor: v.manufacturer, version: v.biosVersion, date: v.biosDate,
                                               major: v.biosMajor, minor: v.biosMinor)),
            (run.smbiosType3, SMBIOSBlob.type3(manufacturer: v.manufacturer, chassisType: v.chassisType,
                                               version: v.version, serial: v.systemSerial, asset: "", sku: v.sku)),
        ]
    }

    /// `-smbios` and machine options for the hardware identity. QEMU option
    /// values double their commas.
    var identityArguments: [String] {
        let v = identity
        let p = { (url: URL) in url.path(percentEncoded: false) }
        func q(_ s: String) -> String { s.replacingOccurrences(of: ",", with: ",,") }
        return [
            "-smbios", "file=\(p(run.smbiosType0))",
            "-smbios", "type=1,manufacturer=\(q(v.manufacturer)),product=\(q(v.product)),version=\(q(v.version))"
                + ",serial=\(v.systemSerial),uuid=\(v.uuid),sku=\(q(v.sku)),family=\(q(v.family))",
            "-smbios", "type=2,manufacturer=\(q(v.manufacturer)),product=\(q(v.boardProduct)),version=\(q(v.boardVersion))"
                + ",serial=\(v.boardSerial)",
            "-smbios", "file=\(p(run.smbiosType3))",
            "-smbios", "type=4,manufacturer=\(q(v.cpuManufacturer)),version=\(q(v.cpuVersion))"
                + (v.cpuMaxMHz.map { ",max-speed=\($0),current-speed=\($0)" } ?? ""),
            "-smbios", "type=17,manufacturer=\(q(v.memoryManufacturer)),loc_pfx=\(q(v.memoryLocator))",
        ]
    }

    /// The VM's persisted media (`VMConfig.media`, ids `m0`, `m1`, ...)
    /// followed by this launch's extra drives, in boot-priority order.
    public var removableDrives: [RemovableDrive] {
        // Quarantine with files off: no attached disks or ISOs. Drives for
        // this launch only (the image build's installer and setup disk)
        // still go in.
        let attached = config.allows(.files) ? config.media : []
        let persisted = attached.enumerated().map { i, m in
            RemovableDrive(id: "m\(i)", file: m.url, isCDROM: m.kind == .cdrom)
        }
        return persisted + options.removableDrives
    }

    /// Virtio-serial port names the guest agent opens (docs/06).
    public static let agentPortName = "app.seemless.agent.0"
    public static let bulkPortName = "app.seemless.bulk.0"

    public var arguments: [String] {
        let p = { (url: URL) in url.path(percentEncoded: false) }
        var a: [String] = []
        a += ["-name", "seemless-\(config.name)", "-nodefaults", "-no-user-config"]
        if stack.layout == .appBundle {
            // QEMU looks for data in <exe>/../share/qemu, which a bundle
            // does not have (Contents/Resources/qemu instead).
            a += ["-L", p(stack.dataDirectory)]
        }
        let v = identity
        // ACPI table headers say Apple and the Mac's model, not
        // "BOCHS"/"BXPC". With patch 0005 the FADT names no hypervisor
        // vendor ("QEMU"), which is what makes Windows report "Virtual
        // machine: Yes".
        let hyp = features.contains(.hypervisorVendorID) ? ",x-hypervisor-vendor-id=" : ""
        a += ["-machine", "virt,highmem=on,x-oem-id=\(v.acpiOEMID),x-oem-table-id=\(v.acpiOEMTableID)\(hyp)"]
        a += ["-accel", "hvf,ipa-granule-size=0x1000"]
        a += ["-cpu", "host"]
        a += ["-smp", "cpus=\(config.cpuCount),sockets=1,cores=\(config.cpuCount),threads=1"]
        a += ["-m", "\(config.memoryMiB)"]
        a += ["-drive", "if=pflash,format=raw,unit=0,readonly=on,file=\(p(stack.firmwareCode))"]
        a += ["-drive", "if=pflash,format=raw,unit=1,file=\(p(files.efiVars))"]

        // QEMU's own Cocoa window feeds AppKit events straight into QEMU,
        // past Seemless's real-input checks: developer builds only
        // (docs/spikes/real-input-only.md §5). Release builds export instead.
        #if SEEMLESS_INPUT_AUTOMATION
        let display = options.display
        #else
        let display = options.display == .cocoaWindow ? LaunchOptions.Display.exported : options.display
        #endif
        // The preferred mode of scanout 0's EDID and display info at boot.
        let mode = options.initialDisplay.map { ",xres=\($0.width),yres=\($0.height)" } ?? ""
        switch display {
        case .cocoaWindow:
            a += ["-device", "virtio-ramfb-gl,hostmem=8G,blob=true,venus=true,neptune=true,max_outputs=2\(mode)"]
            a += ["-display", "cocoa,gl=es"]
        case .exported:
            a += ["-device", "virtio-ramfb-gl,hostmem=8G,blob=true,venus=true,neptune=true,max_outputs=2\(mode)"]
            a += ["-display", "seemless,gl=es,service=\(DisplayExport.serviceName(for: run))"]
        case .headless:
            a += ["-device", "virtio-ramfb,max_outputs=2\(mode)"]
            a += ["-display", "none"]
        }

        // Boot order is expressed with bootindex, which edk2 reads from
        // fw_cfg "bootorder" (lower first).
        let drives = removableDrives
        let removableFirst = config.boot.order == .removableFirst
        let diskIndex = removableFirst ? drives.count + 1 : 1
        // The disk's name and serial (model and firmware revision need
        // patches/qemu/0004; without it the disk still says "QEMU NVMe Ctrl").
        let model = features.contains(.nvmeModel) ? ",model=\(v.diskModel.replacingOccurrences(of: ",", with: ",,")),firmware-rev=\(v.diskFirmware.replacingOccurrences(of: ",", with: ",,"))" : ""
        a += ["-device", "nvme,drive=sys,serial=\(v.diskSerial)\(model),bootindex=\(diskIndex)"]
        a += ["-drive", "if=none,id=sys,file=\(p(files.systemDisk)),format=qcow2,discard=unmap,cache=writethrough,aio=threads"]
        if config.boot.firmwareTimeoutSeconds > 0 {
            a += ["-boot", "menu=on,splash-time=\(config.boot.firmwareTimeoutSeconds * 1000)"]
        }

        a += ["-device", "qemu-xhci,id=usb"]
        a += ["-device", "usb-kbd,bus=usb.0", "-device", "usb-tablet,bus=usb.0"]
        for (i, drive) in drives.enumerated() {
            let media = drive.isCDROM ? ",media=cdrom,readonly=on" : ""
            let index = removableFirst ? i + 1 : i + 2
            a += ["-drive", "if=none,id=\(drive.id),file=\(p(drive.file)),format=raw\(media)"]
            a += ["-device", "usb-storage,bus=usb.0,drive=\(drive.id),removable=on,bootindex=\(index)"]
        }

        // Quarantine leaves out every device whose connection is off
        // (VMConfig.allows, Quarantine).
        switch config.effectiveNetwork {
        case .user:
            let forwards = config.portForwards
                .map { ",hostfwd=\($0.proto.rawValue):127.0.0.1:\($0.hostPort)-:\($0.guestPort)" }
                .joined()
            a += ["-netdev", "user,id=n0\(forwards)"]
            a += ["-device", "virtio-net-pci,netdev=n0,mac=\(config.effectiveMACAddress)"]
        case .vmnetShared:
            a += ["-netdev", "vmnet-shared,id=n0"]
            a += ["-device", "virtio-net-pci,netdev=n0,mac=\(config.effectiveMACAddress)"]
        case .none:
            break
        }

        if config.allows(.agent) {
            a += ["-device", "virtio-serial-pci"]
            a += ["-chardev", "socket,id=agent,path=\(p(run.agentSocket)),server=on,wait=off"]
            a += ["-device", "virtserialport,chardev=agent,name=\(Self.agentPortName)"]
            a += ["-chardev", "socket,id=bulk,path=\(p(run.bulkSocket)),server=on,wait=off"]
            a += ["-device", "virtserialport,chardev=bulk,name=\(Self.bulkPortName)"]
        }

        if config.boot.tpm {
            a += ["-chardev", "socket,id=tpm,path=\(p(run.swtpmSocket))"]
            a += ["-tpmdev", "emulator,id=tpm0,chardev=tpm", "-device", "tpm-tis-device,tpmdev=tpm0"]
        }

        if config.allows(.audio) {
            a += ["-audiodev", "coreaudio,id=a0", "-device", "usb-audio,bus=usb.0,audiodev=a0"]
        }
        a += identityArguments
        a += ["-rtc", "base=localtime"]
        if let serial = options.serialLog {
            a += ["-serial", "file:\(p(serial))"]
        }
        a += ["-qmp", "unix:\(p(run.qmpSocket)),server=on,wait=off"]
        a += ["-qmp", "unix:\(p(run.controlSocket)),server=on,wait=off"]
        // Guest input: a monitor on QEMU's stdin, a socket only the owning
        // process holds (`VMProcess`), never a path. Patched QEMU
        // (patches/qemu/0006) refuses input on every other monitor
        // (docs/spikes/real-input-only.md §4).
        a += ["-chardev", "socket,id=\(Self.inputChardev),fd=0", "-mon", "chardev=\(Self.inputChardev),mode=control"]
        if options.startPaused { a += ["-S"] }
        return a
    }

    /// The chardev patches/qemu/0006 accepts guest input from.
    public static let inputChardev = "seemless-input"

    /// Environment additions for the QEMU process (docs/02; S1 findings).
    public var environment: [String: String] {
        let p = { (url: URL) in url.path(percentEncoded: false) }
        var env = [
            "ANGLE_DEFAULT_PLATFORM": "metal",
            // virglrenderer defaults to d3dmetal when this is unset, so it is
            // always set explicitly (render_worker.c).
            "NPT_BACKEND": config.graphicsBackend.rawValue,
        ]
        switch stack.layout {
        case .prefix:
            // build/prefix dylibs carry absolute install names; ANGLE and
            // DXMT are dlopened by leaf name and found through this path.
            env["DYLD_FALLBACK_LIBRARY_PATH"] = "\(p(stack.libDirectory)):\(p(stack.angleLibDirectory))"
        case .appBundle:
            // Signed binaries with entitlements ignore DYLD_* variables, so
            // the bundle relies on LC_RPATH (leaf-name dlopen searches it).
            // The render server path compiled into virglrenderer points at
            // build/prefix; this override is read with getenv.
            env["RENDER_SERVER_EXEC_PATH"] = p(stack.renderServer)
        }
        // D3D11 and DXGI come from DXMT's umbrella. D3D12 comes from it too
        // (D3c, WP7.10) unless the VM's setting picks the vkd3d-proton
        // fallback (D3a, WP7.5). D3DMetal provides its own D3D12, so its
        // default is kept.
        if config.graphicsBackend == .dxmt {
            env["NPT_D3D11_LIBRARY_PATH"] = p(stack.dxmtLibrary)
            env["NPT_DXGI_LIBRARY_PATH"] = p(stack.dxmtLibrary)
            env["NPT_D3D12_LIBRARY_PATH"] = p(stack.d3d12Library(for: config.d3d12Implementation))
            switch config.d3d12Implementation {
            case .dxmt:
                // The VM's "Direct3D 12 submission" setting (WP7.10d). Always
                // set, so the renderer never falls back to a default of its own.
                env["DXMT_D3D12_METAL4"] = config.d3d12Submission == .metal4 ? "1" : "0"
            case .vkd3dProton:
                env["VKD3D_SHADER_CACHE_PATH"] = p(files.shaderCache)
            }
        }
        // Venus (the guest's Vulkan) is on for every VM; its host driver is the
        // VM's "Vulkan driver" setting (WP7.11, D22; patches/virglrenderer/0003).
        env["VKR_VULKAN_LIBRARY_PATH"] = p(stack.vulkanLibrary(for: config.vulkanDriver))
        env.merge(options.environmentOverrides) { $1 }
        return env
    }

    /// Prefixes of variables that steer the graphics stack inside QEMU's
    /// renderer (DXMT, Neptune, vkd3d-proton, MoltenVK, Metal, ANGLE, the
    /// render server, dyld). Owner, 2026-12-14: no environment switches;
    /// every setting is configuration in the app. So QEMU sees only the
    /// values `environment` sets: same-prefix variables from the user's own
    /// environment are dropped.
    public static let rendererVariablePrefixes = [
        "DXMT_", "NPT_", "VKD3D_", "MVK_", "MTL_", "METAL_", "VIRGL_", "RENDER_SERVER_", "ANGLE_", "DYLD_",
        "GALLIUM_", "MESA_", "LIBGL_", "VKR_", "VK_",
    ]

    /// The full environment for a QEMU (or bench host) process: the
    /// inherited one without renderer variables, plus `additions`.
    public static func processEnvironment(inherited: [String: String], additions: [String: String]) -> [String: String] {
        inherited.filter { key, _ in !rendererVariablePrefixes.contains { key.hasPrefix($0) } }
            .merging(additions) { $1 }
    }

    /// swtpm arguments for this VM (TPM 2.0, state persisted per VM).
    public var swtpmArguments: [String] {
        let p = { (url: URL) in url.path(percentEncoded: false) }
        return [
            "socket", "--tpm2",
            "--tpmstate", "dir=\(p(files.tpmState))",
            "--ctrl", "type=unixio,path=\(p(run.swtpmSocket))",
            "--log", "file=\(p(run.swtpmLog)),level=5",
            "--terminate",
        ]
    }
}
