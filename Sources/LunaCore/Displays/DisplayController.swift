import AppKit
import CPrivate
import CoreGraphics
import Observation

/// A display Luna turned off, kept so it can be turned back on.
public struct DisabledDisplay: Identifiable, Equatable, Sendable {
    public var id: CGDirectDisplayID
    public var name: String
}

/// Knows which displays are connected and keeps Luna's controls, dimming and overlays in step with them
/// through hot-plugs, sleep and wake.
@MainActor @Observable
public final class DisplayController {
    public private(set) var displays: [Display] = []
    public private(set) var disabled: [DisabledDisplay] = []
    public let settings: AppSettings
    public let isPreview: Bool

    @ObservationIgnored public let store: DisplayStore
    @ObservationIgnored public private(set) var auto: AutoBrightness!
    @ObservationIgnored private let corners = CornerMask()
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var brightnessObservers: [CGDirectDisplayID: BrightnessObserver] = [:]
    /// Turns a display off or on; replaced in tests.
    @ObservationIgnored var setDisplayEnabled: (Bool, CGDirectDisplayID) -> Bool = { enabled, id in
        DisplayPower.setEnabled(enabled, display: id)
    }
    /// Finds DDC channels for displays, leaving out services already in use; replaced in tests.
    @ObservationIgnored var discoverChannels:
        ([(id: CGDirectDisplayID, identity: DisplayIdentity)], Set<String>) -> [CGDirectDisplayID: DDCChannel] = {
            DDCDiscovery.channels(for: $0, excluding: $1)
        }
    /// Whether this Mac can turn displays off; on in tests that exercise it.
    @ObservationIgnored var canSwitchDisplays: Bool

    public init(settings: AppSettings, store: DisplayStore = DisplayStore(), preview: [PreviewDisplay]? = nil) {
        self.settings = settings
        self.store = store
        isPreview = preview != nil
        canSwitchDisplays = preview == nil && DisplayPower.isAvailable
        auto = AutoBrightness(controller: self)
        if let preview {
            displays = preview.enumerated().map { $1.makeDisplay(index: $0, app: settings, store: store) }
        }
    }

    /// Replaces the display list (tests only).
    func setDisplaysForTesting(_ list: [Display]) {
        displays = list
        for display in list { adopt(display) }
    }

    /// Connects a new display to auto brightness and to DDC discovery.
    private func adopt(_ display: Display) {
        display.onUserBrightness = { [weak self] display in self?.auto.userAdjusted(display) }
        display.requestDDC = { [weak self] display in self?.connectDDC(to: display) }
    }

    /// Looks for a DDC channel for one display, e.g. when Settings switches it from Software to Hardware.
    func connectDDC(to display: Display) {
        guard display.ddc == nil, display.kind == .external || display.kind == .apple else { return }
        let taken = Set(displays.compactMap { $0.ddc?.key })
        guard let channel = discoverChannels([(display.id, display.identity)], taken)[display.id] else { return }
        display.ddc = channel
        if display.kind == .external { display.control = .ddc }
        Task { await display.probe() }
    }

    // MARK: Lifecycle

    public func start() {
        guard !isPreview else { return }
        // Clear any dimming a previous run left behind (if it didn't quit cleanly).
        CGDisplayRestoreColorSyncSettings()
        restoreDisplaysTurnedOff()

        DisplayControllerRegistry.current = self
        CGDisplayRegisterReconfigurationCallback(displayReconfigured, nil)
        let center = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        observers = [
            center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main)
            {
                _ in MainActor.assumeIsolated { self.scheduleRefresh() }
            },
            workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { self.didWake() }
            },
            workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { self.didWake() }
            },
            // Travelling: Sun's guess from the time zone moves with it.
            center.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    NSTimeZone.resetSystemTimeZone()
                    self.auto.update()
                }
            },
        ]
        refresh()
        updateCorners()
    }

    /// Turns back on the displays a previous run left off. One that won't come back stays listed, with its
    /// Turn On row, for a few launches; after that it has most likely gone for good (and macOS turns a display
    /// on again when it's plugged back in).
    func restoreDisplaysTurnedOff() {
        var failed: [CGDirectDisplayID] = []
        for id in settings.disabledDisplays where !setDisplayEnabled(true, id) {
            if settings.failedRestores.filter({ $0 == id }).count < Self.restoreLaunches - 1 { failed.append(id) }
        }
        settings.failedRestores = settings.failedRestores.filter(failed.contains) + failed
        settings.disabledDisplays = failed
        disabled = failed.map { DisabledDisplay(id: $0, name: "Display") }
    }

    static let restoreLaunches = 3

    /// Retry counts belong to one incident: a display back on (or turned off afresh) starts from zero.
    private func forgetFailedRestores(except kept: [CGDirectDisplayID]) {
        if settings.failedRestores.contains(where: { !kept.contains($0) }) {
            settings.failedRestores.removeAll { !kept.contains($0) }
        }
    }

    /// Leaves every display as macOS would have it: undimmed, no overlays, nothing turned off.
    public func stop() {
        for display in displays { display.detach() }
        Dimmer.shared.resetAll()
        corners.hide()
        // One that won't turn back on stays on the list, so the next launch tries again.
        settings.disabledDisplays = settings.disabledDisplays.filter { !setDisplayEnabled(true, $0) }
        disabled.removeAll { !settings.disabledDisplays.contains($0.id) }
        forgetFailedRestores(except: settings.disabledDisplays)
        auto.stop()
        for observer in brightnessObservers.values { observer.stop() }
        brightnessObservers.removeAll()
        store.flush()
    }

    func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    private func didWake() {
        for display in displays { display.ddc?.pause(for: 3) }
        Task {
            try? await Task.sleep(for: .seconds(3))
            refresh()
            Dimmer.shared.reapply()
            for display in displays { display.reapply() }
            auto.update()
        }
    }

    // MARK: Finding displays

    public func refresh() {
        guard !isPreview else { return }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return }
        let active = ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }

        var next: [Display] = []
        var added: [Display] = []
        for id in active {
            if let existing = displays.first(where: { $0.id == id }) {
                next.append(existing)
            } else if let display = makeDisplay(id) {
                next.append(display)
                added.append(display)
            }
        }
        for gone in displays where !next.contains(where: { $0 === gone }) { gone.detach() }

        assignDDC(among: next)

        displays = next.sorted(by: Self.order)
        for display in added {
            NSLog(
                "Luna: found %@ (%@, id %u, vendor %04X, product %04X)%@", display.name, display.kind.rawValue,
                display.id,
                display.identity.vendor ?? 0, display.identity.product ?? 0,
                display.ddc != nil ? " with a DDC channel" : "")
        }
        // Back on by other means (unplugged and plugged in again, or macOS woke it): nothing left to restore.
        disabled.removeAll { item in active.contains(item.id) }
        if settings.disabledDisplays.contains(where: active.contains) {
            settings.disabledDisplays.removeAll(where: active.contains)
        }
        forgetFailedRestores(except: settings.disabledDisplays)
        for display in displays { display.screenChanged() }
        for display in added {
            adopt(display)
            // Start from where the display is now: macOS's value for Apple displays, the monitor's own
            // (read by `probe`) over DDC. Only the software parts (dimming, XDR) are restored at once.
            if display.control == .apple, let value = AppleNative.brightness(display.id) {
                display.systemBrightnessChanged(value)
            }
            display.applyBrightness(hardware: false)
            Task { await display.probe() }
        }
        observeSystemBrightness()
        updateCorners()
        auto.update()
    }

    /// Gives DDC channels to the displays among `list` that lack one. Channels are matched all at once
    /// (matching weighs every pair), and ones already driving a display stay theirs. Apple-controlled monitors
    /// and monitors set to Software dimming get one too, for contrast, volume and input; their brightness
    /// stays with macOS or software.
    func assignDDC(among list: [Display]) {
        let needDDC = list.filter { ($0.kind == .external || $0.kind == .apple) && $0.ddc == nil }
        guard !needDDC.isEmpty else { return }
        let taken = Set(list.compactMap { $0.ddc?.key })
        let channels = discoverChannels(needDDC.map { ($0.id, $0.identity) }, taken)
        for display in needDDC {
            guard let channel = channels[display.id] else { continue }
            display.ddc = channel
            if display.kind == .external, display.settings.method != .software { display.control = .ddc }
        }
    }

    /// Keeps Apple displays' sliders in step with the brightness keys and Control Center, and feeds "Match Mac".
    private func observeSystemBrightness() {
        let apple = Set(displays.filter { $0.control == .apple }.map(\.id))
        for (id, observer) in brightnessObservers where !apple.contains(id) {
            observer.stop()
            brightnessObservers[id] = nil
        }
        for display in displays where display.control == .apple && brightnessObservers[display.id] == nil {
            brightnessObservers[display.id] = BrightnessObserver(display: display.id) {
                [weak self, weak display] value in
                guard let self, let display else { return }
                display.systemBrightnessChanged(value)
                if display === self.syncSource { self.auto.sourceChanged(value) }
            }
        }
    }

    private func makeDisplay(_ id: CGDirectDisplayID) -> Display? {
        let uuid: String = {
            guard let cfUUID = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return "display-\(id)" }
            return CFUUIDCreateString(nil, cfUUID) as String
        }()
        let info = (LunaCoreDisplayCreateInfoDictionary(id) as NSDictionary?) as? [String: Any] ?? [:]
        var identity = DisplayIdentity(info: info)
        if identity.vendor == nil { identity.vendor = Int(CGDisplayVendorNumber(id)) }
        if identity.product == nil { identity.product = Int(CGDisplayModelNumber(id)) }
        if identity.serial == nil { identity.serial = Int(CGDisplaySerialNumber(id)) }

        let screenName = NSScreen.with(displayID: id)?.localizedName
        let name = screenName ?? identity.name ?? "Display"
        let kind: DisplayKind
        if CGDisplayIsBuiltin(id) != 0 {
            kind = .builtin
        } else if AppleNative.canControl(id) {
            kind = .apple
        } else if Self.looksVirtual(name: name, info: info) {
            kind = .virtual
        } else {
            kind = .external
        }

        let method = store[uuid].method
        let control: Control =
            switch kind {
            case .builtin, .apple: method == .software ? .software : .apple
            case .external, .virtual: .software
            }
        return Display(
            id: id, uuid: uuid, name: name, kind: kind, identity: identity, control: control, app: settings,
            store: store)
    }

    private static func looksVirtual(name: String, info: [String: Any]) -> Bool {
        if (info["kCGDisplayIsAirPlay"] as? Bool) == true || (info["kCGDisplayIsVirtualDevice"] as? Bool) == true {
            return true
        }
        let lower = name.lowercased()
        return ["sidecar", "ipad", "airplay", "virtual", "displaylink", "dummy", "luna display"].contains {
            lower.contains($0)
        }
    }

    /// Built-in first, then left to right as arranged in System Settings.
    private static func order(_ a: Display, _ b: Display) -> Bool {
        if (a.kind == .builtin) != (b.kind == .builtin) { return a.kind == .builtin }
        let ax = NSScreen.with(displayID: a.id)?.frame.minX ?? 0
        let bx = NSScreen.with(displayID: b.id)?.frame.minX ?? 0
        return ax != bx ? ax < bx : a.id < b.id
    }

    // MARK: Queries

    /// The display the brightness keys should change: under the pointer, or the main one.
    public var displayUnderPointer: Display? {
        let point = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }),
            let id = screen.displayID, let display = displays.first(where: { $0.id == id })
        {
            return display
        }
        return mainDisplay
    }

    public var mainDisplay: Display? {
        displays.first { $0.id == CGMainDisplayID() } ?? displays.first
    }

    /// The display "Match Mac" follows: the built-in one, else an Apple monitor.
    public var syncSource: Display? {
        displays.first { $0.kind == .builtin && $0.control == .apple }
            ?? displays.first { $0.kind == .apple && $0.control == .apple }
    }

    public var canSync: Bool { syncSource != nil && displays.count > 1 }

    // MARK: All displays

    /// The "All displays" slider's level: the displays' average, with XDR counting as 100%. One scale for every
    /// display, so 50% here means 50% on each card, whatever each display's own slider looks like.
    public var groupLevel: Level {
        guard !displays.isEmpty else { return Level(brightness: 0) }
        let total = displays.map { min($0.level.signed, 1) }.reduce(0, +)
        return Level(signed: total / Double(displays.count))
    }

    /// The "All displays" slider's track: dimming below 0% when that's allowed, never XDR.
    public var groupZones: SliderZones { SliderZones(dimming: settings.allowDimming, xdr: false) }

    /// Moves every display to the same level. Displays in XDR come down into the normal range.
    public func setGroupLevel(_ level: Level) {
        let level = Level(dim: level.dim, brightness: level.brightness)
        for display in displays { display.setLevel(level) }
    }

    /// After "Dim below 0%" is turned off nothing may stay dimmed: displays below 0% go to 0%.
    public func dimmingSettingChanged() {
        guard !settings.allowDimming else { return }
        for display in displays where display.level.dim > 0 {
            display.setLevel(Level(brightness: 0), byUser: false)
        }
    }

    // MARK: Turning displays off

    /// Only with another display left to show things on. Counts displays still on, so a second click before
    /// the display list catches up can't turn off the last one.
    public func canTurnOff(_ display: Display) -> Bool {
        let stillOn = displays.filter { candidate in !disabled.contains { $0.id == candidate.id } }
        return canSwitchDisplays && stillOn.count > 1 && stillOn.contains { $0 === display }
    }

    public func turnOff(_ display: Display) {
        guard canTurnOff(display) else { return }
        let item = DisabledDisplay(id: display.id, name: display.name)
        // If macOS refuses, the display carries on exactly as it was (a glide included).
        if setDisplayEnabled(false, display.id) {
            display.detach()
            disabled.append(item)
            settings.disabledDisplays.append(item.id)
            settings.failedRestores.removeAll { $0 == item.id }
            // Gone from the panel at once; the refresh confirms it.
            displays.removeAll { $0 === display }
            scheduleRefresh()
        }
    }

    /// Turns a display back on. Only if that works are its records dropped; otherwise the row stays to try
    /// again, and quitting or relaunching Luna retries it too.
    @discardableResult
    public func turnOn(_ item: DisabledDisplay) -> Bool {
        guard setDisplayEnabled(true, item.id) else { return false }
        disabled.removeAll { $0.id == item.id }
        settings.disabledDisplays.removeAll { $0 == item.id }
        settings.failedRestores.removeAll { $0 == item.id }
        scheduleRefresh()
        return true
    }

    // MARK: Rounded corners

    public var cornerWindowCount: Int { corners.windowCount }

    public func updateCorners() {
        guard !isPreview else { return }
        if settings.roundedCorners {
            corners.show(radius: settings.cornerRadius)
        } else {
            corners.hide()
        }
    }
}

private func displayReconfigured(
    _ display: CGDirectDisplayID, _ flags: CGDisplayChangeSummaryFlags, _ context: UnsafeMutableRawPointer?
) {
    guard !flags.contains(.beginConfigurationFlag) else { return }
    Task { @MainActor in DisplayControllerRegistry.current?.scheduleRefresh() }
}

/// The reconfiguration callback is a C function, so it finds the controller here.
@MainActor
enum DisplayControllerRegistry {
    static weak var current: DisplayController?
}
