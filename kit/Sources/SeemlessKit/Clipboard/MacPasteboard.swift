import AppKit

/// Reads the Mac's general pasteboard for the clipboard bridge (WP4.5a).
/// Only what `GuestClipboard` uses: the types (privacy markers), text, PNG
/// and TIFF of the first item.
public enum MacPasteboard {
    /// The general pasteboard's change count (cheap; polled every 250 ms).
    public static var changeCount: Int { NSPasteboard.general.changeCount }

    /// The pasteboard as it is now. Nothing but types is read when it is
    /// marked concealed or transient.
    public static func read(_ pasteboard: NSPasteboard = .general) -> PasteboardContents {
        let types = (pasteboard.pasteboardItems ?? []).flatMap { $0.types.map(\.rawValue) }
        var contents = PasteboardContents(types: types)
        if types.contains(GuestClipboard.concealedType) || types.contains(GuestClipboard.transientType) { return contents }
        guard let item = pasteboard.pasteboardItems?.first else { return contents }
        contents.text = item.string(forType: .string)
        contents.png = item.data(forType: .png)
        if contents.png == nil { contents.tiff = item.data(forType: .tiff) }
        return contents
    }
}
