import SeemlessKit
import SwiftUI

/// Edits a copy of the config; saving goes through `VMManager.update`,
/// which grows the disk if needed. Read-only while the VM runs.
/// `embedded`: the VM page's Settings tab (Revert instead of Cancel, no
/// fixed size, the page's backdrop shows through).
struct VMSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let original: VMConfig
    let locked: Bool
    var embedded = false
    @State private var config: VMConfig
    @State private var saving = false
    @State private var systemSounds: Bool
    @State private var resolution: DisplayResolution?

    init(original: VMConfig, locked: Bool, embedded: Bool = false) {
        self.original = original
        self.locked = locked
        self.embedded = embedded
        _config = State(initialValue: original)
        _systemSounds = State(initialValue: original.systemSounds)
    }

    /// The presets, plus a picked size that isn't one (from `seemlessctl`).
    static func resolutionChoices(_ current: DisplayResolution) -> [DisplayResolution] {
        var list = DisplayResolution.presets
        if case .fixed = current, !list.contains(current) { list.append(current) }
        return list
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if locked {
                    Section {
                        Label("Shut down the VM to change its settings.", systemImage: "lock.fill")
                            .foregroundStyle(.secondary)
                    }
                }
                HardwareFields(config: $config, minimumDiskGiB: original.diskSizeGiB)
                    .disabled(locked)
                Section("Boot & Firmware") {
                    Picker("Boot order", selection: $config.boot.order) {
                        ForEach(VMConfig.BootSettings.Order.allCases, id: \.self) { Text(Format.bootOrder($0)) }
                    }
                    Stepper(value: $config.boot.firmwareTimeoutSeconds, in: 0...30) {
                        LabeledContent("Firmware menu wait",
                                       value: config.boot.firmwareTimeoutSeconds == 0 ? "None" : "\(config.boot.firmwareTimeoutSeconds) s")
                    }
                    Toggle(isOn: $config.boot.tpm) {
                        Text("TPM 2.0")
                        Text("Windows 11 requires a TPM. Turn off only to troubleshoot.")
                    }
                }
                .disabled(locked)
                Section("Graphics & Network") {
                    Picker("Direct3D backend", selection: $config.graphicsBackend) {
                        ForEach(VMConfig.GraphicsBackend.allCases, id: \.self) { Text(Format.graphics($0)) }
                    }
                    if config.graphicsBackend == .dxmt {
                        Picker(selection: $config.d3d12Implementation) {
                            ForEach(VMConfig.D3D12Implementation.allCases, id: \.self) { Text(Format.d3d12Implementation($0)) }
                        } label: {
                            Text("Direct3D 12")
                            Text("DXMT is the default. vkd3d-proton is the fallback while games are tested on DXMT.")
                        }
                    }
                    if config.graphicsBackend == .dxmt && config.d3d12Implementation == .dxmt {
                        Picker(selection: $config.d3d12Submission) {
                            ForEach(VMConfig.D3D12Submission.allCases, id: \.self) { Text(Format.d3d12Submission($0)) }
                        } label: {
                            Text("Direct3D 12 submission")
                            Text("Metal 4 is the default. Metal 3 is faster in scenes with many draws for now.")
                        }
                    }
                    if config.quarantine?.network == false {
                        Label("Quarantine has the network off: the VM gets no network card.", systemImage: "shield.lefthalf.filled")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("Network", selection: $config.network) {
                        Text(Format.network(.user)).tag(VMConfig.NetworkMode.user)
                        Text(Format.network(.vmnetShared)).tag(VMConfig.NetworkMode.vmnetShared)
                        Text(Format.network(.none)).tag(VMConfig.NetworkMode.none)
                    }
                    if config.network == .user {
                        PortForwardsEditor(forwards: $config.portForwards)
                    }
                    LabeledContent("MAC address") {
                        Text(config.macAddress).font(.body.monospaced()).textSelection(.enabled)
                    }
                }
                .disabled(locked)
                Section("Sound") {
                    // Applied at once, also while the VM runs.
                    Toggle(isOn: Binding(get: { systemSounds }, set: { on in
                        systemSounds = on
                        Task { await model.setSystemSounds(original.name, on) }
                    })) {
                        Text("Windows system sounds")
                        Text("Off: only programs make sound (no startup, sign-in, error or notification sounds). On: Windows’ default sounds. Applies right away.")
                    }
                }
                Section("Display") {
                    // Applied at once, also while the VM runs.
                    let prefs = model.displayPreferences(original.name)
                    let current = resolution ?? prefs.resolution
                    let auto = GuestDisplayTarget.resolve(.auto, scaling: prefs.scaling, displays: HostDisplay.current())
                    Picker(selection: Binding(get: { current }, set: { r in
                        resolution = r
                        var p = model.displayPreferences(original.name)
                        p.resolution = r
                        model.setDisplayPreferences(original.name, p)
                    })) {
                        Text(auto.map { "Match the Mac’s display (\($0.width) × \($0.height))" } ?? "Match the Mac’s display")
                            .tag(DisplayResolution.auto)
                        Divider()
                        ForEach(Self.resolutionChoices(current), id: \.self) { r in
                            if case .fixed(let w, let h) = r { Text("\(w) × \(h)").tag(r) }
                        }
                    } label: {
                        Text("Windows resolution")
                        Text("Match follows the Mac’s built-in display: its points with Standard scaling, its pixels with Retina (Display ▸ Scaling). Used when the VM starts and in Zen; the desktop window then sizes Windows to itself. A picked resolution stays put and the window scales it.")
                    }
                }
                HardwareIdentityFields(identity: $config.hardwareIdentity,
                                       changed: config.hardwareIdentity != original.hardwareIdentity)
                    .disabled(locked)
                QuarantineFields(config: $config)
                    .disabled(locked)
                let errors = config.validationErrors()
                if !errors.isEmpty {
                    Section {
                        ForEach(errors, id: \.self) { Label($0, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(embedded ? .hidden : .automatic)

            HStack {
                if config.diskSizeGiB > original.diskSizeGiB {
                    Label("The disk grows to \(config.diskSizeGiB) GB. Extend the partition in Windows afterwards.",
                          systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if embedded {
                    Button("Revert") {
                        config = original
                        systemSounds = original.systemSounds
                    }
                    .disabled(locked || saving || (config == original && systemSounds == original.systemSounds))
                } else {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                Button("Save") {
                    saving = true
                    Task {
                        var c = config
                        c.systemSounds = systemSounds
                        if await model.save(c), !embedded { dismiss() }
                        saving = false
                    }
                }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(locked || saving || config == original || !config.validationErrors().isEmpty)
            }
            .padding(16)
        }
        .frame(width: embedded ? nil : 520, height: embedded ? nil : 640)
        .frame(maxWidth: embedded ? 720 : nil)
        .navigationTitle(embedded ? original.name : "\(original.name) Settings")
    }
}

/// CPU, memory and disk controls, shared with the New VM sheet.
struct HardwareFields: View {
    @Binding var config: VMConfig
    var minimumDiskGiB: Int = 32
    private let host = HostInfo.current

    var body: some View {
        Section("Hardware") {
            let maxMemoryGiB = max(4, (host.memoryMiB - 2048) / 1024)
            LabeledContent("Processors") {
                HStack {
                    Slider(value: Binding(get: { Double(config.cpuCount) }, set: { config.cpuCount = Int($0) }),
                           in: 1...Double(host.logicalCores), step: 1)
                    Text("\(config.cpuCount)").monospacedDigit().frame(width: 28, alignment: .trailing)
                }
            }
            LabeledContent("Memory") {
                HStack {
                    Slider(value: Binding(get: { Double(config.memoryMiB / 1024) }, set: { config.memoryMiB = Int($0) * 1024 }),
                           in: 4...Double(maxMemoryGiB), step: 1)
                    Text(Format.memory(config.memoryMiB)).monospacedDigit().frame(width: 52, alignment: .trailing)
                }
            }
            LabeledContent("Disk size") {
                HStack {
                    Slider(value: Binding(get: { Double(config.diskSizeGiB) }, set: { config.diskSizeGiB = Int($0) }),
                           in: Double(minimumDiskGiB)...Double(max(minimumDiskGiB + 32, 512)), step: 8)
                    Text("\(config.diskSizeGiB) GB").monospacedDigit().frame(width: 58, alignment: .trailing)
                }
            }
            Text("Recommended: \(host.defaultVCPUs) processors and \(Format.memory(host.defaultMemoryMiB)) on this Mac. Disks grow as Windows uses them and can only be made larger.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct PortForwardsEditor: View {
    @Binding var forwards: [VMConfig.PortForward]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Port forwards")
                Spacer()
                Button("Add", systemImage: "plus") {
                    forwards.append(.init(hostPort: 3389, guestPort: 3389))
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .controlSize(.small)
            }
            if forwards.isEmpty {
                Text("None. Forwarded ports listen on 127.0.0.1 only.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(forwards.indices, id: \.self) { i in
                HStack(spacing: 8) {
                    Picker("", selection: $forwards[i].proto) {
                        Text("TCP").tag(VMConfig.PortForward.Proto.tcp)
                        Text("UDP").tag(VMConfig.PortForward.Proto.udp)
                    }
                    .labelsHidden().frame(width: 70)
                    TextField("Mac", value: $forwards[i].hostPort, format: .number.grouping(.never))
                        .frame(width: 70)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    TextField("Windows", value: $forwards[i].guestPort, format: .number.grouping(.never))
                        .frame(width: 70)
                    Spacer()
                    Button("Remove", systemImage: "minus.circle") { forwards.remove(at: i) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                .textFieldStyle(.roundedBorder)
            }
        }
    }
}

/// "Present as a physical PC" (`HardwareIdentity`, docs/spikes/vm-identity.md).
struct HardwareIdentityFields: View {
    @Binding var identity: HardwareIdentity
    /// True when the edit differs from the saved identity (warn about reactivation).
    var changed: Bool

    var body: some View {
        Section("Hardware Identity") {
            Toggle(isOn: Binding(get: { identity.enabled }, set: { on in
                identity.enabled = on
                if on { identity = identity.withSeed() }
            })) {
                Text("Present as a physical PC")
                Text(HardwareIdentity.summary)
            }
            if identity.enabled {
                Picker("Kind of PC", selection: $identity.profile) {
                    Text("Laptop").tag(HardwareIdentity.Profile.laptop)
                    Text("Desktop").tag(HardwareIdentity.Profile.desktop)
                }
                TextField("Manufacturer", text: optional($identity.manufacturer), prompt: Text("Contoso"))
                TextField("Model", text: optional($identity.model),
                          prompt: Text(identity.profile == .laptop ? "Contoso Book 14" : "Contoso Mini 5"))
                let values = identity.values(cpuBrand: HardwareIdentity.hostCPUBrand)
                LabeledContent("Serial number") {
                    HStack {
                        Text(values.systemSerial).font(.body.monospaced()).textSelection(.enabled)
                        Button("New") { identity.seed = HardwareIdentity.randomSeed() }
                            .help("New random serial numbers and UUID")
                    }
                }
                TextField(text: optional($identity.macOUI), prompt: Text("keep the 02:… MAC")) {
                    Text("Network card OUI")
                    Text("Six hex digits of a vendor prefix you may use. Seemless picks none: every real one belongs to a vendor.")
                }
                .font(.body.monospaced())
            }
            if changed && identity.enabled {
                Label("Windows sees different hardware at the next start and may ask to be activated again. Take a disk snapshot first.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func optional(_ value: Binding<String?>) -> Binding<String> {
        Binding(get: { value.wrappedValue ?? "" },
                set: { value.wrappedValue = $0.isEmpty ? nil : $0 })
    }
}
