import SeemlessKit
import SwiftUI

/// The VM page's content: the Windows programs installed in the guest, as
/// a plain grid of icons and names (no card around it); a click starts one,
/// in Zen as its own Mac app (docs/05 "Programs view"). Search lives in the
/// window toolbar (`.searchable`), the filter and sort in
/// `ProgramFilterMenu` beside it.
struct ProgramsGrid: View {
    @Environment(AppModel.self) private var model
    var item: AppModel.Item
    var query: String

    private var name: String { item.id }
    private var running: Bool { item.status.state == .running }
    private var agentOff: Bool { item.config.allows(.agent) == false }

    var body: some View {
        let state = model.programsState(name)
        VStack(alignment: .leading, spacing: 10) {
            if running && !agentOff && !state.programs.isEmpty { title(state) }
            content(state)
        }
    }

    /// One quiet line over the grid (the tab already says Programs):
    /// "Apps · 21 of 47".
    private func title(_ state: ProgramsState) -> some View {
        let prefs = model.programPreferences(name)
        let shown = GuestPrograms.view(state.programs, filter: prefs.filter, sort: prefs.sort, query: query, usage: prefs.usage)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(query.isEmpty ? "\(prefs.filter.title) · \(shown.count) of \(state.programs.count)" : "\(shown.count) found")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            if state.phase == .loading {
                ProgressView().controlSize(.mini)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: States

    @ViewBuilder private func content(_ state: ProgramsState) -> some View {
        if agentOff {
            Placeholder(symbol: "lock.shield", title: "Guest agent is off",
                        message: "This VM is quarantined with its guest agent off. Turn it on in Settings ▸ Quarantine to list and open programs.")
        } else if !running {
            Placeholder(symbol: "square.grid.3x3", title: "Programs",
                        message: item.status.state == .paused ? "Resume the VM to open its programs."
                            : "Start the VM to see its Windows programs. Opening one shows it as its own Mac app.")
        } else if state.programs.isEmpty && (state.phase == .idle || state.phase == .loading) {
            Placeholder(symbol: "hourglass", title: "Reading programs…",
                        message: "Asking Windows for its Start menu and Store apps.") {
                ProgressView().controlSize(.small)
            }
        } else if case .failed(let why) = state.phase, state.programs.isEmpty {
            Placeholder(symbol: "exclamationmark.triangle", title: "Can’t list programs yet", message: why) {
                Button("Try Again") { model.loadPrograms(name) }
                    .buttonStyle(.glass)
            }
        } else {
            grid(state)
        }
    }

    @ViewBuilder private func grid(_ state: ProgramsState) -> some View {
        let prefs = model.programPreferences(name)
        let shown = GuestPrograms.view(state.programs, filter: prefs.filter, sort: prefs.sort, query: query, usage: prefs.usage)
        if shown.isEmpty {
            let empty = query.isEmpty
            Placeholder(symbol: empty && prefs.filter == .recent ? "clock" : "magnifyingglass",
                        title: empty ? (prefs.filter == .recent ? "Nothing opened yet" : "No \(prefs.filter.title.lowercased())")
                                     : "No results for “\(query)”",
                        message: empty && prefs.filter == .recent ? "Programs you open from here show up in Recently Used."
                                                                  : "Try another filter or search.") {
                if prefs.filter != .all {
                    Button("Show All Programs") { model.updateProgramPreferences(name) { $0.filter = .all } }
                        .buttonStyle(.glass)
                }
            }
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 78, maximum: 92), spacing: 6, alignment: .top)],
                      alignment: .leading, spacing: 8) {
                ForEach(shown) { p in
                    ProgramTile(program: p, icon: state.icons[p.iconID],
                                launching: state.launching == p.key,
                                disabled: state.launching != nil) {
                        model.launchProgram(name, p)
                    }
                }
            }
        }
    }
}

/// The toolbar's filter and sort, with counts (All 47 · Store 15).
struct ProgramFilterMenu: View {
    @Environment(AppModel.self) private var model
    var name: String

    var body: some View {
        let state = model.programsState(name)
        let prefs = model.programPreferences(name)
        let counts = GuestPrograms.counts(state.programs, usage: prefs.usage)
        Menu {
            Picker("Show", selection: Binding(get: { prefs.filter },
                                              set: { f in model.updateProgramPreferences(name) { $0.filter = f } })) {
                ForEach(ProgramFilter.allCases, id: \.self) { f in
                    Text(state.programs.isEmpty ? f.title : "\(f.title)  \(counts[f] ?? 0)").tag(f)
                }
            }
            .pickerStyle(.inline)
            Picker("Sort By", selection: Binding(get: { prefs.sort },
                                                 set: { v in model.updateProgramPreferences(name) { $0.sort = v } })) {
                ForEach(ProgramSort.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Label("Filter: \(prefs.filter.title)",
                  systemImage: prefs.filter == .apps ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .menuIndicator(.hidden)
        .help("Filter and sort programs (\(prefs.filter.title), by \(prefs.sort.title.lowercased()))")
    }
}

/// One program: its icon with no plate, the name under it; a soft
/// highlight on hover.
private struct ProgramTile: View {
    var program: GuestProgram
    var icon: NSImage?
    var launching: Bool
    var disabled: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                ZStack {
                    if let icon {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                    } else {
                        Text(program.name.first.map { String($0).uppercased() } ?? "?")
                            .font(.system(size: 19, weight: .medium, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(Color.secondary.opacity(0.5).gradient, in: .rect(cornerRadius: 10))
                    }
                    if launching {
                        ProgressView().controlSize(.small)
                            .padding(6)
                            .background(.regularMaterial, in: .circle)
                    }
                }
                .frame(width: 48, height: 48)
                Text(program.name)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .top)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(.primary.opacity(hovering && !disabled ? 0.07 : 0), in: .rect(cornerRadius: 10))
            .contentShape(.rect(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(disabled && !launching)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(program.isStoreApp ? "\(program.name) (Store app)" : program.name)
        .accessibilityLabel("Open \(program.name)")
    }
}

private struct Placeholder<Actions: View>: View {
    var symbol: String
    var title: String
    var message: String
    @ViewBuilder var actions: Actions

    init(symbol: String, title: String, message: String, @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.symbol = symbol
        self.title = title
        self.message = message
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title).font(.headline)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            actions.padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
    }
}

/// Loads the VM's programs (and agent version, Windows build) while it
/// runs, whatever tab is shown: the header chips use them too. Again when
/// Zen connects or leaves (the agent connection changes); retried until
/// the agent answers.
struct LoadPrograms: ViewModifier {
    @Environment(AppModel.self) private var model
    var item: AppModel.Item

    private var name: String { item.id }
    private var running: Bool { item.status.state == .running }

    func body(content: Content) -> some View {
        content.task(id: "\(name) \(running) \(model.isInZen(name))") {
            guard running, item.config.allows(.agent) else { return }
            model.loadPrograms(name)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                switch model.programsState(name).phase {
                case .loaded:
                    model.runOpenProgram(name)
                    return
                case .failed:
                    try? await Task.sleep(for: .seconds(8))
                    model.loadPrograms(name)
                default:
                    continue
                }
            }
        }
    }
}
