import Foundation

/// Output of a guest program turned into plain text for the terminal view
/// (docs/06 "Session agent: interactive programs"). The guest is untrusted:
/// bytes are decoded as UTF-8 (invalid → U+FFFD) and escape sequences (CSI,
/// OSC, DCS, SOS, PM, APC and two-byte ESC sequences), C0 and C1 controls
/// other than tab, line feed and carriage return, backspace, bidi overrides,
/// isolates and zero-width characters are removed. Stateful, so sequences
/// and characters split across chunks are handled.
public struct TerminalFilter: Sendable {
    private enum State: Sendable { case text, escape, csi, string, stringEscape }
    private var state = State.text
    private var pending: [UInt8] = []
    /// Bytes inside one escape sequence before it is abandoned.
    private var sequenceBytes = 0
    static let maxSequence = 4096

    public init() {}

    /// Text from the next chunk (may hold `\n`, `\r` and `\t`).
    public mutating func feed(_ data: Data) -> String {
        var bytes = pending
        bytes.append(contentsOf: data)
        pending = []
        // Keep an incomplete UTF-8 sequence at the end for the next chunk.
        var end = bytes.count
        var back = 0
        while back < 3, end - back - 1 >= 0 {
            let b = bytes[end - back - 1]
            if b & 0xC0 == 0x80 { back += 1; continue }
            let need = b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : b >= 0xC0 ? 2 : 1
            if need > back + 1 { end = end - back - 1 }
            break
        }
        pending = Array(bytes[end...])
        let text = String(decoding: bytes[..<end], as: UTF8.self)
        return filter(text)
    }

    /// Whatever is held back (an incomplete character) as text.
    public mutating func flush() -> String {
        let rest = pending
        pending = []
        return rest.isEmpty ? "" : filter(String(decoding: rest, as: UTF8.self))
    }

    private mutating func filter(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for u in text.unicodeScalars {
            let v = u.value
            switch state {
            case .text:
                if v == 0x1B { state = .escape; sequenceBytes = 0; continue }
                if v == 0x9B { state = .csi; sequenceBytes = 0; continue }             // C1 CSI
                if v == 0x9D || v == 0x90 || v == 0x98 || v == 0x9E || v == 0x9F { state = .string; sequenceBytes = 0; continue }
                if v == 0x0A || v == 0x0D || v == 0x09 { out.append(u); continue }
                if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) { continue }
                if ConsoleText.isInvisible(u) { continue }
                out.append(u)
            case .escape:
                switch v {
                case 0x5B: state = .csi                                                     // [
                case 0x5D, 0x50, 0x58, 0x5E, 0x5F: state = .string                          // ] P X ^ _
                case 0x20...0x2F: sequenceBytes += 1                                        // intermediates
                    if sequenceBytes > 8 { state = .text }
                default: state = .text                                                      // final byte
                }
            case .csi:
                sequenceBytes += 1
                if (0x40...0x7E).contains(v) || sequenceBytes > Self.maxSequence { state = .text }
                else if v == 0x1B { state = .escape; sequenceBytes = 0 }
            case .string:
                sequenceBytes += 1
                if v == 0x07 || v == 0x9C || sequenceBytes > Self.maxSequence { state = .text }  // BEL, ST
                else if v == 0x1B { state = .stringEscape }
            case .stringEscape:
                state = v == 0x5C ? .text : .string                                          // ESC \
            }
        }
        return String(out)
    }
}

/// The terminal's scrollback: lines of one kind each, the last one open.
public struct TerminalScreen: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case output, error
        /// A command the user entered, with the prompt it was entered at.
        case command(prompt: String)
        /// A note from Seemless (shell started, ended, output dropped).
        case note
    }

    public struct Line: Sendable, Equatable, Identifiable {
        public var id: UInt64
        public var kind: Kind
        public var text: String
    }

    public static let maxLines = 5000
    public static let maxLineLength = 4096

    public private(set) var lines: [Line] = []
    /// Whether the last line is still being written (no line break yet).
    private var open = false
    private var nextID: UInt64 = 1
    /// Bumped on every change (views follow it).
    public private(set) var revision: UInt64 = 0

    public init() {}

    /// Appends filtered text of `kind` (`\n` ends a line, `\r` rewinds it).
    public mutating func write(_ text: String, kind: Kind) {
        guard !text.isEmpty else { return }
        revision += 1
        for ch in text {
            switch ch {
            case "\n", "\r\n":
                if !open || lines.last?.kind != kind { newLine(kind) }
                open = false
            case "\r":
                if open, lines.last?.kind == kind { lines[lines.count - 1].text = "" }
            default:
                if !open || lines.last?.kind != kind { newLine(kind) }
                if lines[lines.count - 1].text.count < Self.maxLineLength {
                    lines[lines.count - 1].text.append(ch == "\t" ? "    " : String(ch))
                } else if !lines[lines.count - 1].text.hasSuffix("…") {
                    lines[lines.count - 1].text.append("…")
                }
            }
        }
    }

    /// A whole line of its own (commands and notes).
    public mutating func line(_ text: String, kind: Kind) {
        revision += 1
        if open, lines.last?.text.isEmpty == true { lines.removeLast() }
        newLine(kind)
        lines[lines.count - 1].text = String(text.prefix(Self.maxLineLength))
        open = false
    }

    public mutating func clear() {
        revision += 1
        lines.removeAll()
        open = false
    }

    /// Everything as text (Copy).
    public var text: String {
        lines.map { l in
            if case .command(let p) = l.kind { return "\(p) \(l.text)" }
            return l.text
        }.joined(separator: "\n")
    }

    private mutating func newLine(_ kind: Kind) {
        lines.append(Line(id: nextID, kind: kind, text: ""))
        nextID += 1
        open = true
        if lines.count > Self.maxLines { lines.removeFirst(lines.count - Self.maxLines) }
    }
}
