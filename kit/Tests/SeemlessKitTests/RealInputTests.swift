import CoreGraphics
import Foundation
import IOKit
import Synchronization
import Testing
@testable import SeemlessKit

// Real peripherals only (docs/spikes/real-input-only.md). Fixtures are this
// Mac's registry ancestries and event fields, measured 2026-12-15.

enum RealInputFixtures {
    static let platformTail: [HIDRegistryNode] = [
        HIDRegistryNode(className: "AppleARMIODevice", name: "dockchannel-mtp"),
        HIDRegistryNode(className: "AppleH15IO"),
        HIDRegistryNode(className: "IOPlatformDevice", name: "arm-io"),
        HIDRegistryNode(className: "AppleARMPE"),
        HIDRegistryNode(className: "IOPlatformExpertDevice", name: "J504AP"),
        HIDRegistryNode(className: "IORegistryEntry", name: "Root"),
    ]
    static let resourcesTail: [HIDRegistryNode] = [
        HIDRegistryNode(className: "IOHIDResource"),
        HIDRegistryNode(className: "IOResources"),
        HIDRegistryNode(className: "IOPlatformExpertDevice", name: "J504AP"),
        HIDRegistryNode(className: "IORegistryEntry", name: "Root"),
    ]

    /// 0x100000a33: the MacBook's keyboard.
    static let builtInKeyboard: [HIDRegistryNode] = [
        HIDRegistryNode(className: "AppleHIDKeyboardEventDriverV2", transport: "FIFO"),
        HIDRegistryNode(className: "IOHIDInterface", transport: "FIFO"),
        HIDRegistryNode(className: "AppleHIDTransportHIDDevice", transport: "FIFO",
                        product: "Apple Internal Keyboard / Trackpad"),
        HIDRegistryNode(className: "AppleHIDTransportInterface", name: "keyboard"),
        HIDRegistryNode(className: "AppleHIDTransportDeviceFIFO"),
    ] + platformTail

    /// 0x100013f77's chain: a DriverKit driver for a wired USB device.
    static let usbDevice: [HIDRegistryNode] = [
        HIDRegistryNode(className: "AppleUserHIDDevice", name: "AppleUserUSBHostHIDDevice", transport: "USB",
                        product: "USB Mouse"),
        HIDRegistryNode(className: "IOUSBHostInterface"),
        HIDRegistryNode(className: "IOUSBHostDevice", name: "USB Mouse"),
        HIDRegistryNode(className: "AppleUSB20XHCIARMPort"),
        HIDRegistryNode(className: "AppleT8122USBXHCI"),
    ] + platformTail

    /// 0x100016f3b: the Bluetooth LE keyboard (userland, made by BTLEServer).
    static func bleKeyboard(creator: String = "pid 565, BTLEServer", transport: String = "Bluetooth Low Energy") -> [HIDRegistryNode] {
        [
            HIDRegistryNode(className: "AppleUserHIDEventService", name: "AppleUserHIDEventDriver", transport: transport),
            HIDRegistryNode(className: "IOHIDInterface", transport: transport),
            HIDRegistryNode(className: "IOHIDUserDevice", transport: transport, product: "Touch@LOFREE", virtualDevice: false),
            HIDRegistryNode(className: "IOHIDResourceDeviceUserClient", userClientCreator: creator),
        ] + resourcesTail
    }

    /// WindowServer's keyboard backlight: claims USB, but is virtual.
    static let backlight: [HIDRegistryNode] = [
        HIDRegistryNode(className: "IOHIDUserDevice", transport: "USB", product: "Keyboard Backlight", virtualDevice: true),
        HIDRegistryNode(className: "IOHIDResourceDeviceUserClient", userClientCreator: "pid 410, WindowServer"),
    ] + resourcesTail

    /// A DriverKit virtual keyboard (Karabiner-VirtualHIDDevice's shape).
    static let driverKitVirtual: [HIDRegistryNode] = [
        HIDRegistryNode(className: "IOHIDEventDriver", transport: "USB"),
        HIDRegistryNode(className: "IOHIDInterface", transport: "USB"),
        HIDRegistryNode(className: "IOUserHIDDevice", name: "org_pqrs_Karabiner_DriverKit_VirtualHIDKeyboard",
                        transport: "USB", product: "Karabiner DriverKit VirtualHIDKeyboard"),
        HIDRegistryNode(className: "IOUserResources"),
    ] + resourcesTail.dropFirst()
}

@Suite struct RealInputTests {
    typealias F = RealInputFixtures
    private let appleOK: (HIDDeviceCreator) -> Bool = { _ in true }

    // MARK: Event provenance (measured fields)

    @Test func realEventsPass() {
        // Real key on the built-in keyboard: pid 0, state 1, sender 0x100000a33.
        #expect(InputProvenance.check(InputEventOrigin(sourcePID: 0, sourceStateID: 1, senderID: 0x1_0000_0A33))
                == .physical(senderID: 0x1_0000_0A33))
    }

    @Test func postedEventsFail() {
        #expect(InputProvenance.check(InputEventOrigin(sourcePID: 4242, sourceStateID: 1, senderID: 7))
                == .rejected(.postedByProcess(pid: 4242)))
        #expect(InputProvenance.check(InputEventOrigin(sourcePID: 0, sourceStateID: 0, senderID: 7))
                == .rejected(.notHIDSystem(stateID: 0)))
        #expect(InputProvenance.check(InputEventOrigin(sourcePID: 0, sourceStateID: -1, senderID: 7))
                == .rejected(.notHIDSystem(stateID: -1)))
        #expect(InputProvenance.check(InputEventOrigin(sourcePID: 0, sourceStateID: 1, senderID: 0)) == .rejected(.noSender))
        #expect(InputProvenance.check(InputEventOrigin(nil)) == .rejected(.noSystemEvent))
    }

    @Test func eventMadeInThisProcessCarriesOurPID() throws {
        // Even with the HID system's state, a CGEvent this process creates
        // carries its pid (measured: "keyDown pid=<own> state=1").
        let source = try #require(CGEventSource(stateID: .hidSystemState))
        let event = try #require(CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true))
        #expect(InputProvenance.check(InputEventOrigin(event)) == .rejected(.postedByProcess(pid: Int64(getpid()))))
        let mouse = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                         mouseCursorPosition: .zero, mouseButton: .left))
        #expect(!InputProvenance.check(InputEventOrigin(mouse)).isPhysical)
    }

    // MARK: Devices

    @Test func physicalDevicesPass() throws {
        #expect(try HIDDeviceClassifier.classify(F.builtInKeyboard, creatorIsAppleDaemon: appleOK).get()
                == PhysicalHIDDevice(product: "Apple Internal Keyboard / Trackpad", transport: "FIFO"))
        #expect(try HIDDeviceClassifier.classify(F.usbDevice, creatorIsAppleDaemon: appleOK).get().transport == "USB")
        #expect(try HIDDeviceClassifier.classify(F.bleKeyboard(), creatorIsAppleDaemon: appleOK).get()
                == PhysicalHIDDevice(product: "Touch@LOFREE", transport: "Bluetooth Low Energy"))
        #expect((try? HIDDeviceClassifier.classify(F.bleKeyboard(creator: "pid 77, bluetoothd", transport: "Bluetooth"),
                                                   creatorIsAppleDaemon: appleOK).get()) != nil)
    }

    @Test func virtualDevicesFail() {
        #expect(HIDDeviceClassifier.classify(F.backlight, creatorIsAppleDaemon: appleOK)
                == .failure(.virtualDevice(product: "Keyboard Backlight")))
        #expect(HIDDeviceClassifier.classify(F.driverKitVirtual, creatorIsAppleDaemon: appleOK)
                == .failure(.softwareDevice(product: "Karabiner DriverKit VirtualHIDKeyboard", creator: "a driver")))
        #expect(HIDDeviceClassifier.classify([], creatorIsAppleDaemon: appleOK) == .failure(.notFound))
    }

    @Test func userlandDeviceNeedsAppleBluetoothDaemon() {
        // A macro or remote-control app's IOHIDUserDevice claiming Bluetooth.
        #expect(HIDDeviceClassifier.classify(F.bleKeyboard(creator: "pid 900, MacroTool"), creatorIsAppleDaemon: appleOK)
                == .failure(.softwareDevice(product: "Touch@LOFREE", creator: "pid 900, MacroTool")))
        // Named BTLEServer but not Apple's binary (copied or renamed).
        #expect(HIDDeviceClassifier.classify(F.bleKeyboard(), creatorIsAppleDaemon: { _ in false })
                == .failure(.softwareDevice(product: "Touch@LOFREE", creator: "pid 565, BTLEServer")))
        // BTLEServer making a non-Bluetooth device.
        #expect(!((try? HIDDeviceClassifier.classify(F.bleKeyboard(transport: "USB"), creatorIsAppleDaemon: appleOK).get()) != nil))
        // Unparseable creator.
        #expect(!((try? HIDDeviceClassifier.classify(F.bleKeyboard(creator: "BTLEServer"), creatorIsAppleDaemon: appleOK).get()) != nil))
    }

    @Test func deviceWithoutHardwareParentFails() {
        let orphan = [HIDRegistryNode(className: "IOHIDEventDriver", transport: "USB", product: "Ghost")]
        #expect(HIDDeviceClassifier.classify(orphan, creatorIsAppleDaemon: appleOK) == .failure(.noHardwareParent(product: "Ghost")))
    }

    @Test func creatorParsing() {
        #expect(HIDDeviceCreator("pid 565, BTLEServer") == HIDDeviceCreator(pid: 565, name: "BTLEServer"))
        #expect(HIDDeviceCreator("pid x, BTLEServer") == nil)
        #expect(HIDDeviceCreator("pid 0, kernel_task") == nil)
        #expect(HIDDeviceCreator("") == nil)
    }

    @Test func appleDaemonCheckRejectsOtherProcesses() {
        // This test process is neither BTLEServer nor Apple-signed.
        #expect(!HIDDeviceClassifier.appleDaemonCheck(HIDDeviceCreator(pid: getpid(), name: "BTLEServer")))
        #expect(!HIDDeviceClassifier.appleDaemonCheck(HIDDeviceCreator(pid: getpid(), name: "Seemless")))
    }

    @Test func liveRegistryClassifiesThisMacsKeyboard() throws {
        // Every keyboard event service on this Mac: none may be rejected as
        // software unless it really hangs under IOResources without an Apple creator.
        let matching = IOServiceMatching("IOHIDEventService")
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        var builtIn = 0
        while case let s = IOIteratorNext(iterator), s != 0 {
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(s, &id)
            IOObjectRelease(s)
            let chain = HIDDeviceClassifier.ancestry(ofEntryID: id)
            if chain.first?.className == "AppleHIDKeyboardEventDriverV2" {
                builtIn += 1
                #expect((try? HIDDeviceClassifier.classify(chain, creatorIsAppleDaemon: HIDDeviceClassifier.appleDaemonCheck).get()) != nil)
            }
            // Connected Bluetooth keyboards and mice (made by Apple's daemons)
            // must pass too: a wrong daemon path rejected them (2026-12-15).
            if let creator = chain.lazy.compactMap({ $0.userClientCreator.flatMap(HIDDeviceCreator.init) }).first(where: { HIDDeviceClassifier.bluetoothDaemons[$0.name] != nil }),
               chain.contains(where: { $0.transport?.hasPrefix("Bluetooth") == true }) {
                #expect(HIDDeviceClassifier.appleDaemonCheck(creator), "\(creator.name) at pid \(creator.pid) failed the Apple daemon check")
            }
        }
        // CI runners are VMs without a built-in keyboard; nothing to check there.
        _ = builtIn
    }

    // MARK: Gate

    @Test func gateCachesAndRejects() {
        let calls = Mutex(0)
        let gate = RealInputGate(ancestry: { id in
            calls.withLock { $0 += 1 }
            return id == 1 ? F.builtInKeyboard : F.driverKitVirtual
        }, creatorCheck: { _ in true })
        let real = InputEventOrigin(sourcePID: 0, sourceStateID: 1, senderID: 1)
        let virt = InputEventOrigin(sourcePID: 0, sourceStateID: 1, senderID: 2)
        #expect(gate.admit(real, timestamp: 0) == .physical(senderID: 1))
        #expect(gate.admit(real, timestamp: 0) == .physical(senderID: 1))
        #expect(!gate.admit(virt, timestamp: 0).isPhysical)
        #expect(!gate.admit(virt, timestamp: 0).isPhysical)
        let lookups = calls.withLock { $0 }
        #expect(lookups == 2)
        #expect(gate.admit(InputEventOrigin(sourcePID: 99, sourceStateID: 1, senderID: 1), timestamp: 0)
                == .rejected(.postedByProcess(pid: 99)))
    }

    @Test func gateStopsAFirmwareAutoclicker() {
        let gate = RealInputGate(ancestry: { _ in F.usbDevice }, creatorCheck: { _ in true })
        let mouse = InputEventOrigin(sourcePID: 0, sourceStateID: 1, senderID: 5)
        var passed = 0
        for i in 0..<40 where gate.admit(mouse, press: .button(0), timestamp: 100 + Double(i) * 0.05).isPhysical { passed += 1 }
        #expect(passed == 20)   // the first 20 presses (one second at 20/s), then dropped
        // Motion from the same mouse still passes.
        #expect(gate.admit(mouse, timestamp: 102.1).isPhysical)
    }

    // MARK: Cadence

    @Test func humanClickingPasses() {
        var g = PressCadenceGuard()
        // 600 clicks at ~8/s with ±20 ms uniform jitter (SD 11.5 ms) (deterministic pseudo-random).
        var t = 0.0, seed: UInt64 = 42
        for _ in 0..<600 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let jitter = (Double(seed >> 33) / Double(1 << 31) - 0.5) * 0.04
            t += 0.125 + jitter
            let ok = g.press("btn:0", at: t)
            #expect(ok, "press at \(t)")
        }
    }

    @Test func clockedClicksAreDropped() {
        var g = PressCadenceGuard()
        var results: [Bool] = []
        for i in 0..<30 { results.append(g.press("btn:0", at: Double(i) * 0.1)) }
        #expect(results.prefix(20).allSatisfy { $0 })
        #expect(results.dropFirst(20).allSatisfy { !$0 })
        #expect(g.isBlocked("btn:0"))
        // Another button is independent.
        let other = g.press("btn:1", at: 3.0)
        #expect(other)
        // After resting for the cooldown the button works again.
        let rested = g.press("btn:0", at: 2.9 + 1.01)
        #expect(rested)
        #expect(!g.isBlocked("btn:0"))
    }

    @Test func bluetoothQuantisedClickerIsDropped() {
        // A 20/s clicker over BLE: intervals of 45 or 52.5 ms (7.5 ms grid).
        var g = PressCadenceGuard()
        var t = 0.0, dropped = false
        for i in 0..<40 {
            t += i % 2 == 0 ? 0.045 : 0.0525
            if !g.press("btn:0", at: t) { dropped = true }
        }
        #expect(dropped)
    }

    @Test func impossibleRateIsDropped() {
        var g = PressCadenceGuard()
        // 40 presses in one second with plenty of jitter.
        var dropped = false
        for i in 0..<40 {
            let t = Double(i) * 0.025 + (i % 3 == 0 ? 0.008 : i % 3 == 1 ? -0.006 : 0.0)
            if !g.press("key:4", at: t) { dropped = true }
        }
        #expect(dropped)
    }

    @Test func slowRepeatsAfterPausesAreNotARhythm() {
        // Pressing the same key every 3 s (longer than any burst) is fine.
        var g = PressCadenceGuard()
        for i in 0..<20 {
            let ok = g.press("key:36", at: Double(i) * 3.0)
            #expect(ok)
        }
    }
}
