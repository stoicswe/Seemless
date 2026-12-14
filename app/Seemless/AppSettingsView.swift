import SeemlessKit
import SwiftUI

/// Seemless ▸ Settings (⌘,): app-wide settings. Every switch the app has is
/// here or in a VM's settings, never an environment variable (docs/01 D17).
struct AppSettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                GeneralSettingsTab()     // AppPreferencesView.swift
            }
            Tab("Developer", systemImage: "hammer") {
                DeveloperSettingsSection()
            }
        }
        .frame(width: 520)
        .scenePadding()
    }
}

/// Diagnostics and test drivers (`DeveloperSettings`, `<root>/developer.json`;
/// `seemlessctl developer` sets the same file). Read when Zen starts.
struct DeveloperSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var settings = DeveloperSettings()
    @State private var loaded = false

    var body: some View {
        Form {
            Section {
                Toggle("Log Zen diagnostics", isOn: $settings.zenStats)
                Text("Hit tests, window moves, frame counts every 10 s and each click’s guest pixel go to the system log (Console, process Seemless and its program apps).")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("Zen diagnostics") }

            Section {
                TextField("Agent socket", text: optional($settings.zenAgentSocket), prompt: Text("The VM’s own agent channel"))
                Text("A `seemlessctl mock-agent` socket that Zen, the Programs grid and the return watcher use instead of the VM’s agent. Empty: the VM’s agent.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Zen test script", text: optional($settings.zenTestScript),
                          prompt: Text("click:Notepad@40,60; type:hello; wait:500"), axis: .vertical)
                    .lineLimit(1...4)
                Text("Runs in each new Zen session (one process per VM): `click:<title>@x,y`, `type:<text>`, `wait:<ms>`, separated by `;`.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Minimise test in program apps", isOn: Binding(
                    get: { settings.appHostMinimizeTest != nil },
                    set: { settings.appHostMinimizeTest = $0 ? 3 : nil }))
                if let delay = settings.appHostMinimizeTest {
                    Stepper(value: Binding(get: { delay }, set: { settings.appHostMinimizeTest = $0 }),
                            in: DeveloperSettings.minimizeTestRange, step: 0.5) {
                        Text("After \(delay, format: .number.precision(.fractionLength(1))) s, each program app minimises its first window to the Dock, then restores it")
                    }
                }
            } header: { Text("Test drivers") }

            DeveloperLocationsSection()  // AppPreferencesView.swift

            if !settings.problems.isEmpty {
                Section {
                    ForEach(settings.problems, id: \.self) { p in
                        Label("Ignored: \(p)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                }
            }
            Text("Changes apply the next time Zen starts.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .onAppear {
            settings = model.developerSettings()
            loaded = true
        }
        .onChange(of: settings) { _, new in
            if loaded { model.setDeveloperSettings(new) }
        }
    }

    /// An optional string as a text field: empty means nil.
    private func optional(_ value: Binding<String?>) -> Binding<String> {
        Binding(get: { value.wrappedValue ?? "" },
                set: { value.wrappedValue = $0.isEmpty ? nil : $0 })
    }
}

extension AppModel {
    /// The app's developer settings (`<root>/developer.json`), read fresh each time.
    func developerSettings() -> DeveloperSettings { DeveloperSettings.load(layout: layout) }

    func setDeveloperSettings(_ settings: DeveloperSettings) {
        do { try settings.save(layout: layout) } catch {
            self.error = AppError(title: "Couldn’t save the developer settings", message: String(describing: error))
        }
    }
}
