import AppKit
import SeemlessKit
import SwiftUI

/// Seemless ▸ Settings ▸ General: where Seemless keeps its VMs and saves
/// screenshots (`AppPreferences`, the app's user defaults). Replaces the old
/// `SEEMLESS_ROOT` and `SEEMLESS_SCREENSHOT_DIR` variables (docs/01 D17).
struct GeneralSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var prefs = AppPreferences()
    @State private var loaded = false

    var body: some View {
        Form {
            Section {
                FolderField(title: "Storage folder", path: $prefs.storageRoot,
                            placeholder: StorageLayout.default.root.path(percentEncoded: false))
                Text("Disk images, VMs and caches. Seemless uses the new folder from its next launch; VMs in the old one stay there.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.launch.root != nil {
                    Label("This launch uses --root \(model.layout.root.path(percentEncoded: false))", systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: { Text("Storage") }

            Section {
                FolderField(title: "Screenshots", path: $prefs.screenshotDirectory,
                            placeholder: "Where macOS saves screenshots")
            } header: { Text("Screenshots") }

            ProblemsSection(problems: prefs.problems)
        }
        .formStyle(.grouped)
        .onAppear { prefs = .load(); loaded = true }
        .onChange(of: prefs) { _, new in if loaded { save(new) } }
    }

    /// Saves only this tab's values: the Developer section owns the rest.
    private func save(_ new: AppPreferences) {
        var stored = AppPreferences.load()
        stored.storageRoot = new.storageRoot
        stored.screenshotDirectory = new.screenshotDirectory
        stored.save()
    }
}

/// Settings ▸ Developer ▸ Locations and display: where the host stack, image
/// assets and guest drivers come from, the driver download URL, and the
/// display size log (`AppPreferences`). Replaces `SEEMLESS_PREFIX`,
/// `SEEMLESS_IMAGE_ASSETS`, `SEEMLESS_GUEST_DRIVERS`, `SEEMLESS_DRIVERS_URL`
/// and `SEEMLESS_DISPLAY_LOG` (D17). Launch arguments of the same names
/// (`--prefix`, …) override them for one launch.
struct DeveloperLocationsSection: View {
    @State private var prefs = AppPreferences()
    @State private var loaded = false

    var body: some View {
        Section {
            FolderField(title: "Host stack folder", path: $prefs.hostStackPrefix,
                        placeholder: "The app bundle’s, or build/prefix")
            FolderField(title: "Image assets folder", path: $prefs.imageAssets,
                        placeholder: "The app bundle’s, or the repository’s image/")
            FolderField(title: "Guest drivers folder", path: $prefs.guestDrivers,
                        placeholder: "Downloaded, or build/guest-drivers")
            TextField("Driver download URL", text: optional($prefs.driversURL), prompt: Text("The pinned release’s URL"))
            Text("Fetches the same pinned file from another server (tests); its SHA-256 still decides. Folder changes apply at the next launch.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Log display size requests", isOn: $prefs.logDisplaySizeRequests)
            ForEach(prefs.problems, id: \.self) { p in
                Label("Ignored: \(p)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        } header: { Text("Locations and display") }
        .onAppear { prefs = .load(); loaded = true }
        .onChange(of: prefs) { _, new in if loaded { save(new) } }
    }

    /// Saves only this section's values: General owns the rest.
    private func save(_ new: AppPreferences) {
        var stored = AppPreferences.load()
        stored.hostStackPrefix = new.hostStackPrefix
        stored.imageAssets = new.imageAssets
        stored.guestDrivers = new.guestDrivers
        stored.driversURL = new.driversURL
        stored.logDisplaySizeRequests = new.logDisplaySizeRequests
        stored.save()
    }
}

/// A folder path: typed, or picked with Choose…; empty means the default.
private struct FolderField: View {
    var title: String
    @Binding var path: String?
    var placeholder: String

    var body: some View {
        HStack {
            TextField(title, text: optional($path), prompt: Text(placeholder))
            Button("Choose…") { choose() }
            if path != nil {
                Button("Default") { path = nil }
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { path = url.path(percentEncoded: false) }
    }
}

private struct ProblemsSection: View {
    var problems: [String]
    var body: some View {
        if !problems.isEmpty {
            Section {
                ForEach(problems, id: \.self) { p in
                    Label("Ignored: \(p)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
        }
    }
}

/// An optional string as a text field: empty means nil.
private func optional(_ value: Binding<String?>) -> Binding<String> {
    Binding(get: { value.wrappedValue ?? "" },
            set: { value.wrappedValue = $0.isEmpty ? nil : $0 })
}
