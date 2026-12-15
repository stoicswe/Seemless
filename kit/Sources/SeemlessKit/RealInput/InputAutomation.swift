import Foundation

/// Whether this build can inject keyboard or mouse input into a VM for
/// tests (docs/spikes/real-input-only.md §5). Debug builds only
/// (`SEEMLESS_INPUT_AUTOMATION`, Package.swift); release builds have none
/// of that code. There is no setting or argument that changes this.
public enum InputAutomation {
    #if SEEMLESS_INPUT_AUTOMATION
    public static let available = true
    /// Printed by developer builds; `scripts/release/audit-bundle.sh` fails a
    /// bundle whose binaries contain it.
    public static let banner = "developer build: input automation compiled in (never ship this)"
    #else
    public static let available = false
    public static let banner = "release build: real keyboards and mice only"
    #endif

    /// The error for a test switch a release build does not have.
    public static func unavailable(_ what: String) -> String {
        "\(what) types or clicks into the VM and exists only in developer builds (Seemless accepts real keyboards and mice only)"
    }
}
