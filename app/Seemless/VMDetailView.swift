import SeemlessKit
import SwiftUI

/// A VM's page, laid out like FineWine's prefix page (owner, 2026-12-14):
/// the name with a row of chips under it, and views switched by one
/// segmented group in the toolbar: Programs (default), Settings, Info,
/// Log and Terminal (docs/05 "Log/Terminal page").
/// The tab is remembered per VM (`vms/<name>/page.json`). Search and the
/// filter menu belong to Programs; actions are in the "…" menu.
struct VMDetailView: View {
    @Environment(AppModel.self) private var model
    var name: String
    @State private var query = ""

    var body: some View {
        if let item = model.item(name) {
            content(item)
        }
    }

    private func content(_ item: AppModel.Item) -> some View {
        let tab = model.pageTab(name)
        return VStack(alignment: .leading, spacing: 0) {
            HeaderView(item: item)
                .padding(.horizontal, 28)
                .padding(.top, 14)
                .padding(.bottom, 12)
                .frame(maxWidth: 1100, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            switch tab {
            case .programs:
                page {
                    if let build = model.builds[name] {
                        BuildSection(name: name, progress: build)
                    }
                    ProgramsGrid(item: item, query: query)
                }
            case .settings:
                VMSettingsView(original: item.config, locked: item.status.isActive, embedded: true)
                    .id("\(name) \(item.status.isActive)")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            case .info:
                page { InfoPage(item: item) { model.setPageTab(name, .settings) } }
            case .log:
                LogTerminalView(item: item)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(WindowBackdrop(tint: item.status.state == .stopped ? .accentColor : item.status.state.tint))
        .navigationTitle(item.config.name)
        .toolbar(removing: .title)
        .modifier(ProgramSearch(enabled: tab.searches, query: $query))
        .modifier(LoadPrograms(item: item))
        .toolbar {
            ToolbarItem(placement: .navigation) {
                PageTabs(selection: Binding(get: { model.pageTab(name) }, set: { model.setPageTab(name, $0) }))
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarItemGroup(placement: .primaryAction) {
                if tab.searches { ProgramFilterMenu(name: name) }
                ActionsMenu(item: item)
            }
        }
        .onChange(of: name) { query = "" }
        // FineWine's Wine Configuration tool (`runner tool settings`).
        .task(id: model.settingsRequest) {
            guard model.settingsRequest == name else { return }
            model.settingsRequest = nil
            model.setPageTab(name, .settings)
        }
    }

    private func page<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) { content() }
                .padding(.horizontal, 28)
                .padding(.top, 6)
                .padding(.bottom, 20)
                .frame(maxWidth: 1100, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
    }
}

/// The toolbar search, only on the Programs tab.
private struct ProgramSearch: ViewModifier {
    var enabled: Bool
    @Binding var query: String

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $query, placement: .toolbar, prompt: "Search Programs")
        } else {
            content
        }
    }
}

/// The view tabs: one glass capsule, the chosen tab tinted, read by
/// VoiceOver as one control.
private struct PageTabs: View {
    @Binding var selection: VMPageTab

    var body: some View {
        HStack(spacing: 2) {
            ForEach(VMPageTab.allCases) { tab in
                Button { selection = tab } label: {
                    Image(systemName: tab.symbol)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(selection == tab ? Color.accentColor : Color.primary)
                        .frame(width: 40, height: 30)
                        .background(selection == tab ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .capsule)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .help(tab.title)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selection == tab ? .isSelected : [])
            }
        }
        .padding(3)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("View")
    }
}

// MARK: - Header and actions

/// The name, a row of chips (state, Windows, agent, disk, graphics, and
/// notices), and the one main action (Start, or Show Display).
private struct HeaderView: View {
    @Environment(AppModel.self) private var model
    var item: AppModel.Item
    @State private var diskBytes: Int64?

    private var name: String { item.id }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(item.config.name)
                    .font(.title.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                FlowChips(chips: VMChips.make(facts)) { chip in
                    if chip.kind == .tools, model.toolsStatus[name]?.running == false {
                        model.dismissToolsStatus(name)
                    }
                }
            }
            .layoutPriority(0)
            Spacer(minLength: 12)
            mainAction
                .controlSize(.large)
                .disabled(model.busy.contains(name))
                .fixedSize()
        }
        // The disk's size on the Mac, again when the state changes.
        .task(id: "\(name) \(item.status.state.label)") {
            diskBytes = model.diskBytes(name)
        }
    }

    private var facts: VMChipFacts {
        var f = VMChipFacts(state: item.status.state)
        f.inZen = model.isInZen(name)
        let image = model.imageSummary(name)
        let programs = model.programsState(name)
        f.edition = image?.edition
        f.osBuild = programs.osBuild.isEmpty ? image?.build : programs.osBuild
        f.agentVersion = programs.agentVersion.isEmpty ? nil : programs.agentVersion
        f.diskBytes = diskBytes
        f.graphics = Format.graphicsShort(item.config.graphicsBackend)
        f.quarantined = item.config.isQuarantined
        f.tools = model.toolsStatus[name].map { ($0.line, $0.running, $0.failed) }
        return f
    }

    @ViewBuilder private var mainAction: some View {
        switch item.status.state {
        case .stopped, .crashed:
            Button { model.start(name) } label: { Label("Start", systemImage: "play.fill") }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
        case .starting, .stopping:
            ProgressView().controlSize(.small)
        case .running, .paused:
            Button { model.showDisplay(name) } label: { Label("Show Display", systemImage: "display") }
                .buttonStyle(.glass)
                .disabled(item.status.owner == nil)
        }
    }
}

/// Chips in rows that wrap; a finished tools notice is dismissed by a click.
private struct FlowChips: View {
    var chips: [VMChip]
    var tap: (VMChip) -> Void

    var body: some View {
        ChipFlow(spacing: 6) {
            ForEach(chips) { chip in
                ChipView(chip: chip, dismissible: chip.kind == .tools && chip.text != "Installing tools…")
                    .onTapGesture { tap(chip) }
            }
        }
    }
}

private struct ChipView: View {
    var chip: VMChip
    var dismissible: Bool
    @State private var hovering = false

    private var color: Color {
        switch chip.tint {
        case .neutral: return .secondary
        case .green: return .green
        case .yellow: return .yellow
        case .orange: return .orange
        case .red: return .red
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            if chip.kind == .state {
                Circle().fill(color).frame(width: 7, height: 7)
            } else if chip.kind == .tools && chip.tint == .orange {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: chip.symbol).imageScale(.small)
            }
            Text(chip.text).lineLimit(1)
            if dismissible && hovering {
                Image(systemName: "xmark").imageScale(.small).foregroundStyle(.secondary)
            }
        }
        .font(.callout.weight(.medium))
        .foregroundStyle(chip.kind == .state || chip.tint == .neutral ? AnyShapeStyle(.secondary) : AnyShapeStyle(color))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .glassEffect(.regular.tint(chip.tint == .neutral || chip.kind == .state ? nil : color.opacity(0.18)), in: .capsule)
        .onHover { hovering = $0 }
        .help(dismissible ? "\(chip.help) — click to dismiss" : chip.help)
        .textSelection(.enabled)
    }
}

/// A left-aligned wrapping row.
private struct ChipFlow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map { $0.width }.max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for i in row.indices {
                let size = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func rows(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(.unspecified)
            let extra = rows[rows.count - 1].indices.isEmpty ? size.width : size.width + spacing
            if rows[rows.count - 1].width + extra > width, !rows[rows.count - 1].indices.isEmpty {
                rows.append(Row())
            }
            let last = rows.count - 1
            rows[last].width += rows[last].indices.isEmpty ? size.width : size.width + spacing
            rows[last].height = max(rows[last].height, size.height)
            rows[last].indices.append(i)
        }
        return rows
    }
}

/// The toolbar's "…" menu: everything the header used to show as buttons.
private struct ActionsMenu: View {
    @Environment(AppModel.self) private var model
    var item: AppModel.Item

    private var name: String { item.id }

    var body: some View {
        Menu {
            switch item.status.state {
            case .stopped, .crashed:
                Button("Start", systemImage: "play.fill") { model.start(name) }
                Button("Start in Firmware Setup", systemImage: "cpu") { model.start(name, keys: .firmwareSetup) }
                Button("Start from Installer Media", systemImage: "opticaldisc") { model.start(name, keys: .cdPrompt) }
                    .disabled(item.config.media.isEmpty)
                Button("Start Paused", systemImage: "pause") { model.start(name, paused: true) }
                Button("Start in QEMU Window", systemImage: "macwindow") { model.start(name, qemuWindow: true) }
            case .starting, .stopping:
                Button("Force Power Off", systemImage: "bolt.slash", role: .destructive) { model.shutDown(name, force: true) }
            case .running, .paused:
                if model.isInZen(name) {
                    Button("Exit Zen", systemImage: "rectangle.on.rectangle.slash") { model.exitZen(name) }
                } else {
                    Button("Enter Zen", systemImage: "macwindow.on.rectangle") { model.enterZen(name) }
                        .disabled(item.status.state != .running)
                }
                Button("Show Display", systemImage: "display") { model.showDisplay(name) }
                    .disabled(item.status.owner == nil)
                Divider()
                if item.status.state == .paused {
                    Button("Resume", systemImage: "play.fill") { model.resume(name) }
                } else {
                    Button("Pause", systemImage: "pause.fill") { model.pause(name) }
                }
                Button("Take Screenshot", systemImage: "camera") { model.takeScreenshot(name) }
                Button("Install Seemless Tools", systemImage: "shippingbox") { model.installTools(name) }
                    .disabled(model.guestTools == nil || model.toolsStatus[name]?.running == true
                              || !item.config.allows(.agent) || !item.config.allows(.files))
                    .help("Install or reinstall the Seemless agent and Windows drivers from a tools CD. Windows must be signed in.")
                Divider()
                Button("Shut Down", systemImage: "power") { model.shutDown(name) }
                    .disabled(item.status.state == .paused)
                Button("Restart", systemImage: "arrow.clockwise") { model.restart(name) }
                Button("Force Power Off", systemImage: "bolt.slash", role: .destructive) { model.shutDown(name, force: true) }
            }
        } label: {
            Label("Actions", systemImage: "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .disabled(model.busy.contains(name))
        .help("Start, Zen, pause, screenshot, shut down")
    }
}

/// The Info tab: state details, then hardware, boot, media, snapshots
/// and files.
private struct InfoPage: View {
    @Environment(AppModel.self) private var model
    var item: AppModel.Item
    var edit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 9) {
                InfoRow("State", item.status.state.label)
                if let why = item.status.state.crashReason { InfoRow("Reason", why) }
                if let since = item.status.startedAt, item.status.isActive {
                    InfoRow("Running since", since.formatted(date: .abbreviated, time: .shortened))
                }
                if item.status.owner == .elsewhere {
                    InfoRow("Started by", "Terminal (seemlessctl)")
                }
                if item.config.isQuarantined { InfoRow("Quarantine", "On") }
                let programs = model.programsState(item.id)
                if !programs.agentVersion.isEmpty { InfoRow("Guest agent", programs.agentVersion) }
                if !programs.osBuild.isEmpty { InfoRow("Windows build", programs.osBuild) }
                if let tools = model.toolsStatus[item.id] { InfoRow("Seemless tools", tools.line) }
                if let record = model.toolsRecord(item.id) {
                    if let last = record.lastResult { InfoRow("Last tools change", "\(last) (\(record.updated.formatted(date: .abbreviated, time: .shortened)))") }
                    if let e = record.lastError { InfoRow("Tools error", e) }
                    if let next = record.nextUpdateAttempt, next > Date() {
                        InfoRow("Next tools update", "after \(next.formatted(date: .omitted, time: .shortened)) (the old tools keep working)")
                    }
                }
            }
            .padding(.horizontal, SectionMetrics.padding)
            HardwareSection(item: item, edit: edit)
            BootSection(item: item, edit: edit)
            MediaSection(item: item)
            SnapshotSection(item: item)
            FilesSection(item: item)
        }
        .frame(maxWidth: 760, alignment: .leading)
    }
}

// MARK: - Sections

private struct HardwareSection: View {
    @Environment(AppModel.self) private var model
    var item: AppModel.Item
    var edit: () -> Void

    var body: some View {
        let c = item.config
        let disk = model.diskInfo[c.name]
        GlassSection("Hardware", symbol: "cpu") {
            Button("Edit", action: edit)
        } content: {
            VStack(spacing: 9) {
                InfoRow("Processors", "\(c.cpuCount) cores")
                InfoRow("Memory", Format.memory(c.memoryMiB))
                InfoRow("Disk") {
                    if let disk {
                        Text("\(Format.bytes(disk.actualSize)) used of \(c.diskSizeGiB) GB")
                    } else {
                        Text("\(c.diskSizeGiB) GB")
                    }
                }
                if let disk {
                    ProgressView(value: min(1, Double(disk.actualSize) / Double(max(disk.virtualSize, 1))))
                        .tint(.accentColor)
                }
                InfoRow("Graphics", Format.graphics(c.graphicsBackend)
                        + (c.graphicsBackend != .dxmt ? ""
                           : c.d3d12Implementation == .dxmt ? " · D3D12 on \(Format.d3d12Submission(c.d3d12Submission))"
                           : " · D3D12 via vkd3d-proton"))
                InfoRow("Network") {
                    Text(c.isQuarantined && !c.allows(.network)
                         ? "Off (quarantined)"
                         : Format.network(c.network) + (c.portForwards.isEmpty ? "" : " · \(c.portForwards.count) forwards"))
                }
                if let w = c.wacos {
                    InfoRow("Desktop") {
                        HStack(spacing: 6) {
                            Text("WacOS \(w.tag)")
                            ExperimentalBadge()
                        }
                    }
                }
            }
        }
    }
}

private struct BootSection: View {
    @Environment(AppModel.self) private var model
    var item: AppModel.Item
    var edit: () -> Void
    @State private var confirm: Confirm?

    enum Confirm: String, Identifiable {
        case firmware, tpm
        var id: String { rawValue }
    }

    var body: some View {
        let b = item.config.boot
        let stopped = !item.status.isActive
        GlassSection("Boot & Firmware", symbol: "memorychip") {
            if stopped {
                Menu {
                    Button("Reset UEFI Variables…") { confirm = .firmware }
                    Button("Clear TPM…") { confirm = .tpm }.disabled(!b.tpm)
                } label: {
                    Label("More", systemImage: "ellipsis").labelStyle(.iconOnly)
                }
                .menuIndicator(.hidden)
                .help("Reset UEFI variables or clear the TPM")
            }
        } content: {
            VStack(spacing: 9) {
                InfoRow("Boot order", Format.bootOrder(b.order))
                InfoRow("Firmware wait", b.firmwareTimeoutSeconds == 0 ? "None" : "\(b.firmwareTimeoutSeconds) s")
                InfoRow("TPM 2.0", b.tpm ? "On" : "Off")
                InfoRow("Secure Boot", "Not available")
                    .help("The firmware build has no Secure Boot yet (docs/01 D12).")
                Spacer(minLength: 0)
                if stopped {
                    HStack {
                        Button("Firmware Setup", systemImage: "cpu") { model.start(item.id, keys: .firmwareSetup) }
                            .help("Start and press Escape to open the UEFI menu")
                        Spacer()
                        Button("Change…", action: edit)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .padding(.top, 2)
                } else {
                    Text("Shut down to change boot settings.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 2)
                }
            }
        }
        .confirmationDialog(confirm == .tpm ? "Clear the TPM?" : "Reset UEFI variables?",
                            isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            presenting: confirm) { which in
            Button(which == .tpm ? "Clear TPM" : "Reset", role: .destructive) {
                which == .tpm ? model.resetTPM(item.id) : model.resetFirmware(item.id)
            }
        } message: { which in
            Text(which == .tpm
                 ? "BitLocker keys, Windows Hello PINs and anything else sealed to the TPM are lost."
                 : "Boot entries and firmware settings go back to defaults. Windows stays on the disk and boots through its fallback loader.")
        }
    }
}

private struct MediaSection: View {
    @Environment(AppModel.self) private var model
    var item: AppModel.Item

    var body: some View {
        let stopped = !item.status.isActive
        GlassSection("Installer & Media", symbol: "opticaldisc") {
            if !stopped {
                Text("Changes apply at next start").font(.caption).foregroundStyle(.secondary)
            }
        } content: {
            VStack(spacing: 10) {
                ForEach(item.config.media, id: \.path) { m in
                    HStack(spacing: 10) {
                        Image(systemName: m.kind == .cdrom ? "opticaldisc" : "externaldrive")
                            .foregroundStyle(.secondary)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(m.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Text(m.exists ? m.url.deletingLastPathComponent().path(percentEncoded: false) : "File missing")
                                .font(.caption)
                                .foregroundStyle(m.exists ? Color.secondary : Color.red)
                                .lineLimit(1).truncationMode(.head)
                        }
                        Spacer()
                        Text(m.kind == .cdrom ? "CD-ROM" : "USB Disk")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Eject", systemImage: "eject") { model.detach(item.id, path: m.path) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.glass)
                            .disabled(!stopped)
                    }
                }
                if !item.config.allows(.files) {
                    Label("Quarantined: attaching disks and ISOs is off (Settings ▸ Quarantine ▸ Files).",
                          systemImage: "shield.lefthalf.filled")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if stopped {
                    ISODropZone(prompt: item.config.media.isEmpty
                                ? "Drop a Windows ISO or disk image to attach it"
                                : "Drop another ISO or image",
                                compact: !item.config.media.isEmpty) { url in
                        model.attach(item.id, files: [url])
                    }
                } else if item.config.media.isEmpty {
                    Text("No media attached.").font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

private struct SnapshotSection: View {
    @Environment(AppModel.self) private var model
    var item: AppModel.Item
    @State private var naming = false
    @State private var newName = ""
    @State private var reverting: String?

    var body: some View {
        let stopped = !item.status.isActive
        let snapshots = model.diskInfo[item.id]?.snapshots ?? []
        GlassSection("Snapshots", symbol: "clock.arrow.circlepath") {
            Button("Take Snapshot", systemImage: "plus") {
                newName = "snapshot-\(Date().formatted(.iso8601.year().month().day()))"
                naming = true
            }
            .disabled(!stopped)
            .help(stopped ? "Save the disk’s current state" : "Shut down to take a snapshot")
            .popover(isPresented: $naming, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Snapshot name").font(.headline)
                    TextField("Name", text: $newName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 240)
                        .onSubmit(create)
                    HStack {
                        Spacer()
                        Button("Cancel") { naming = false }
                        Button("Take Snapshot", action: create)
                            .buttonStyle(.glassProminent)
                            .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .padding(16)
            }
        } content: {
            if snapshots.isEmpty {
                Text(stopped ? "No snapshots. Take one before trying something risky."
                             : "No snapshots.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 8) {
                    ForEach(snapshots, id: \.id) { s in
                        HStack {
                            Image(systemName: "camera.aperture").foregroundStyle(.secondary)
                            Text(s.name)
                            Spacer()
                            Text(s.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                            Menu {
                                Button("Revert to This Snapshot…") { reverting = s.name }
                                Button("Delete", role: .destructive) { model.snapshot(item.id, .delete, label: s.name) }
                            } label: {
                                Image(systemName: "ellipsis")
                            }
                            .menuIndicator(.hidden)
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .disabled(!stopped)
                        }
                    }
                }
            }
        }
        .confirmationDialog("Revert to “\(reverting ?? "")”?",
                            isPresented: Binding(get: { reverting != nil }, set: { if !$0 { reverting = nil } })) {
            Button("Revert", role: .destructive) {
                if let label = reverting { model.snapshot(item.id, .revert, label: label) }
            }
        } message: {
            Text("Everything written to the disk since this snapshot is lost.")
        }
    }

    private func create() {
        let label = newName.trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty else { return }
        naming = false
        model.snapshot(item.id, .create, label: label)
    }
}

private struct FilesSection: View {
    @Environment(AppModel.self) private var model
    var item: AppModel.Item

    var body: some View {
        GlassSection("Windows & Files", symbol: "folder") {
            EmptyView()
        } content: {
            HStack(spacing: 10) {
                if model.hasWindowsPassword(item.id) {
                    Button("Copy Windows Password", systemImage: "key") { model.copyWindowsPassword(item.id) }
                        .help("Password of the VM’s local Windows account, stored in your Keychain.")
                }
                Button("Logs", systemImage: "doc.text.magnifyingglass") { model.openLogs(item.id) }
                Button("Show in Finder", systemImage: "folder") { model.revealInFinder(item.id) }
                Spacer()
                Text(item.config.macAddress)
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .help("MAC address")
            }
            .buttonStyle(.glass)
            .controlSize(.small)
        }
    }
}

private struct BuildSection: View {
    @Environment(AppModel.self) private var model
    var name: String
    var progress: BuildProgress

    var body: some View {
        GlassSection("Automatic Install", symbol: "wand.and.stars") {
            switch progress.outcome {
            case .running:
                Button("Watch", systemImage: "display") { model.showDisplay(name) }
                    .buttonStyle(.glass).controlSize(.small)
                    .disabled(progress.phase != .installing)
                    .help("Show the install in a window. Seemless needs no input; you can just wait.")
            default:
                if progress.retry != nil {
                    Button("Try Again") { model.retryBuild(name) }
                }
                Button("Dismiss") { model.dismissBuild(name) }
            }
        } content: {
            BuildProgressView(progress: progress, logHeight: 120)
        }
    }
}

/// Staged progress of an automatic install, used by the library and the
/// first-run flow.
struct BuildProgressView: View {
    var progress: BuildProgress
    var logHeight: CGFloat
    @State private var showLog = false

    private static let stages: [(ImageBuilder.Phase, String)] = [
        (.checkingMedia, "Check the Windows ISO"),
        (.preparing, "Create the VM and its setup disk"),
        (.installing, "Install Windows (about 5–15 minutes)"),
        (.finishing, "Finish"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(Self.stages.enumerated()), id: \.offset) { i, stage in
                HStack(spacing: 8) {
                    stageIcon(i)
                        .frame(width: 18)
                    Text(stage.1)
                        .foregroundStyle(state(i) == .pending ? .secondary : .primary)
                    if stage.0 == .installing, state(i) == .active {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(detailLine).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            switch progress.outcome {
            case .running:
                if !progress.hasDrivers {
                    Label("No 3D graphics driver found: Windows installs with basic graphics.", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            case .finished(let status, let dir, let timedOut):
                if progress.succeeded {
                    Label("Windows is installed. It starts in its own window: accept Microsoft’s licence there.",
                          systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                } else {
                    Label(failureText(status: status, timedOut: timedOut), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Open Install Logs") { NSWorkspace.shared.open(dir) }
                    .buttonStyle(.glass).controlSize(.small)
            case .failed(let message):
                Label(message, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            DisclosureGroup("Details", isExpanded: $showLog) {
                ScrollView {
                    Text(progress.lines.joined(separator: "\n"))
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: logHeight)
                .defaultScrollAnchor(.bottom)
            }
            .font(.callout)
        }
    }

    private enum StageState { case done, active, pending, failed }

    private func state(_ i: Int) -> StageState {
        let current = progress.phase.flatMap { p in Self.stages.firstIndex { $0.0 == p } } ?? -1
        switch progress.outcome {
        case .running:
            return i < current ? .done : i == current ? .active : .pending
        case .finished:
            if progress.succeeded { return .done }
            return i < Self.stages.count - 1 ? .done : .failed
        case .failed:
            return i < current ? .done : i == max(current, 0) ? .failed : .pending
        }
    }

    @ViewBuilder
    private func stageIcon(_ i: Int) -> some View {
        switch state(i) {
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .active: ProgressView().controlSize(.small)
        case .pending: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }

    private var detailLine: String {
        let elapsed = Int(Date().timeIntervalSince(progress.started))
        let written = ByteCountFormatter.string(fromByteCount: progress.diskBytes, countStyle: .file)
        return String(format: "%d:%02d · %@ written", elapsed / 60, elapsed % 60, written)
    }

    private func failureText(status: String?, timedOut: Bool) -> String {
        if timedOut { return "Windows Setup did not finish in time, so the VM was turned off. The install logs say how far it got." }
        guard let status else {
            return "Windows Setup never started from the ISO. Check that it is a Windows 11 ARM64 ISO, then delete this VM and try again."
        }
        if status.hasPrefix("ERROR") { return "Windows Setup reported an error (\(status)). The install logs have the details." }
        return "Install ended with status \(status)."
    }
}
