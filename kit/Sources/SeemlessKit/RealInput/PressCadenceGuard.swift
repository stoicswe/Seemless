import Foundation

/// Drops presses that repeat with machine regularity or at a rate no hand
/// reaches: firmware autoclickers, turbo/rapid-fire buttons and key-spam
/// macros stored in a device. These arrive as genuine HID reports from a
/// real device, so timing is the only signal (docs/spikes/real-input-only.md §6).
///
/// Per button or key: once the last `run` intervals between presses have a
/// standard deviation of at most `maxJitter`, or `maxRate` presses fall in
/// one second, presses of that button are dropped until it rests for
/// `cooldown`. Releases always pass (a release without its press is harmless;
/// a dropped release would leave a key stuck).
///
/// People tap with 8–25 ms of jitter even at their fastest; a clocked
/// repeater over USB shows under 1 ms, over Bluetooth LE about one
/// connection interval (7.5 ms quantisation: at most ~3.75 ms deviation).
/// Butterfly clicking reaches about 25 presses a second. With 20 intervals a
/// person with 11.5 ms of jitter shows a window under 4 ms about once in
/// 10⁷ windows (χ² with 19 degrees of freedom); with 10 intervals it was
/// once in ~1,400, too often (measured in RealInputTests' first fixture).
public struct PressCadenceGuard: Sendable {
    public struct Limits: Sendable, Equatable {
        public var run: Int
        public var maxJitter: TimeInterval
        public var maxRate: Int
        public var cooldown: TimeInterval

        public init(run: Int = 20, maxJitter: TimeInterval = 0.004, maxRate: Int = 30, cooldown: TimeInterval = 1.0) {
            self.run = run
            self.maxJitter = maxJitter
            self.maxRate = maxRate
            self.cooldown = cooldown
        }

        public static let standard = Limits()
    }

    /// A button or key: "btn:left", "key:65".
    public typealias Control = String

    public let limits: Limits
    private var presses: [Control: [TimeInterval]] = [:]
    private var blocked: [Control: TimeInterval] = [:]   // control → last press seen while blocked

    public init(limits: Limits = .standard) { self.limits = limits }

    /// True if the press at `time` (seconds, any monotonic clock; the
    /// event's own timestamp) may go to the guest.
    public mutating func press(_ control: Control, at time: TimeInterval) -> Bool {
        if let last = blocked[control] {
            if time - last < limits.cooldown {
                blocked[control] = time
                return false
            }
            blocked[control] = nil
            presses[control] = nil
        }
        var times = presses[control, default: []]
        times.append(time)
        let keep = max(limits.run + 1, limits.maxRate)
        if times.count > keep { times.removeFirst(times.count - keep) }
        presses[control] = times

        let inLastSecond = times.reversed().prefix { time - $0 < 1.0 }.count
        let clocked = times.count > limits.run && Self.isClocked(times.suffix(limits.run + 1), maxJitter: limits.maxJitter)
        if inLastSecond >= limits.maxRate || clocked {
            blocked[control] = time
            presses[control] = nil
            return false
        }
        return true
    }

    /// Whether `control` is being dropped now.
    public func isBlocked(_ control: Control) -> Bool { blocked[control] != nil }

    /// `times.count - 1` intervals with a standard deviation ≤ `maxJitter`.
    static func isClocked<C: Collection>(_ times: C, maxJitter: TimeInterval) -> Bool where C.Element == TimeInterval {
        let t = Array(times)
        guard t.count >= 3 else { return false }
        let intervals = zip(t.dropFirst(), t).map { $0 - $1 }
        // A pause longer than 2 s is a new burst, not a rhythm.
        guard intervals.allSatisfy({ $0 > 0 && $0 < 2.0 }) else { return false }
        let mean = intervals.reduce(0, +) / Double(intervals.count)
        let variance = intervals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(intervals.count)
        return variance.squareRoot() <= maxJitter
    }
}
