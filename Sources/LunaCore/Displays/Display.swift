import AppKit
import CoreGraphics
import Observation

public enum DisplayKind: String, Sendable {
    case builtin
    /// Apple's own monitors, controlled like the built-in display.
    case apple
    /// Monitors reached over DDC/CI (or dimmed in software when they don't answer).
    case external
    /// Sidecar, AirPlay, DisplayLink and other displays without a cable to the GPU.
    case virtual
}

/// How Luna changes a display's brightness.
public enum Control: Sendable, Equatable {
    case apple, ddc, software, preview

    public var label: String {
        switch self {
        case .apple: "Controlled by macOS"
        case .ddc: "Hardware (DDC)"
        case .software: "Software dimming"
        case .preview: "Preview"
        }
    }
}

/// One connected display and everything Luna can do with it.
@MainActor @Observable
public final class Display: Identifiable {
    public let id: CGDirectDisplayID
    /// Stable across reconnects and restarts; settings are saved under it.
    public let uuid: String
    public let systemName: String
    public let kind: DisplayKind
    public let identity: DisplayIdentity

    public internal(set) var control: Control
    public internal(set) var hasContrast = false
    public internal(set) var hasVolume = false
    public internal(set) var hasMute = false
    public internal(set) var hasInput = false
    /// How far past SDR white the screen can go (1 = not at all).
    public internal(set) var edrHeadroom: Double = 1
    public internal(set) var probing = false
    /// The monitor answered a DDC brightness read.
    public internal(set) var hardwareConfirmed = false
    /// The monitor answers DDC at all, even if only with null messages.
    public internal(set) var ddcResponsive = false

    public internal(set) var level: Level
    /// The monitor's contrast, 0–1 of its range.
    public internal(set) var contrast: Double
    public internal(set) var volume: Double
    public internal(set) var muted = false
    public internal(set) var input: UInt16?
    public internal(set) var xdr: Bool

    public var settings: DisplaySettings {
        didSet { store[uuid] = settings }
    }

    @ObservationIgnored let app: AppSettings
    @ObservationIgnored let store: DisplayStore
    @ObservationIgnored var ddc: DDCChannel? {
        didSet {
            ddc?.timing = settings.slowDDC ? .slow : .normal
            lastWrites.removeAll()
        }
    }
    /// The last value written to each control and when, so a glide that keeps landing on the same step (a slow
    /// change over a monitor's 0–100) doesn't send it again 30 times a second.
    @ObservationIgnored private var lastWrites: [UInt8: (value: UInt16, at: Date)] = [:]
    @ObservationIgnored private var ddcMaximum: [UInt8: UInt16] = [:]
    /// XDR without a colour table: the multiply overlay (fallback).
    @ObservationIgnored private var edr: EDROverlay?
    /// Keeps the display's HDR headroom open while the colour table is lifted, where it isn't open anyway.
    @ObservationIgnored private var edrTrigger: EDRTrigger?
    /// How far XDR lifts the colour table (1 = not at all).
    @ObservationIgnored private var gammaBoost = 1.0
    @ObservationIgnored private var boostWatch: Timer?
    /// XDR is lifting the display's brightness right now.
    public var isBoosting: Bool { edr != nil || gammaBoost > 1.001 }
    @ObservationIgnored private var transition: Task<Void, Never>?
    /// Counts changes to each control (by VCP code), so a monitor's reply to an older read can't undo a newer
    /// change: a value read during a probe is only applied if the control wasn't changed since it started.
    @ObservationIgnored private var edits: [UInt8: Int] = [:]
    /// Brightness notifications caused by Luna's own writes are ignored until then.
    @ObservationIgnored private var ownWriteUntil = Date.distantPast
    /// Called after the user changes brightness, so auto brightness can learn from it.
    @ObservationIgnored var onUserBrightness: ((Display) -> Void)?
    /// Asks the controller to look for a DDC channel (when Settings switches to Hardware without one).
    @ObservationIgnored var requestDDC: ((Display) -> Void)?

    init(
        id: CGDirectDisplayID, uuid: String, name: String, kind: DisplayKind, identity: DisplayIdentity,
        control: Control, app: AppSettings, store: DisplayStore
    ) {
        self.id = id
        self.uuid = uuid
        self.systemName = name
        self.kind = kind
        self.identity = identity
        self.control = control
        self.app = app
        self.store = store
        let settings = store[uuid]
        self.settings = settings
        var level = settings.level ?? Level(brightness: 0.7)
        // Saved while "Dim below 0%" was on (this display was away when it was turned off): not any more.
        if !app.allowDimming, level.dim > 0 { level = Level(brightness: 0) }
        self.level = level
        contrast = settings.baseContrast ?? 0.7
        volume = settings.volume ?? 0.5
        xdr = settings.xdr
    }

    // MARK: What the panel shows

    public var name: String {
        if let nickname = settings.nickname?.trimmingCharacters(in: .whitespaces), !nickname.isEmpty {
            return nickname
        }
        return systemName
    }

    /// Apple's XDR panels (MacBook Pro, Pro Display XDR) keep their extra brightness in the backlight, so XDR
    /// makes everything brighter.
    public var hasXDRPanel: Bool {
        edrHeadroom > 1.05 && (kind == .builtin || identity.vendor == Self.appleVendor)
    }

    /// HDR monitors report headroom too, but in HDR mode macOS already runs normal content near the panel's
    /// peak (about 1.2× left at full brightness), so it makes room for XDR by dimming everything else. The boost
    /// then nets out dimmer, and wherever it can't reach (Space swipes, video) the screen visibly dips. Off
    /// unless asked for.
    public var offersXDROnHDRMonitor: Bool { edrHeadroom > 1.05 && !hasXDRPanel }

    public var isXDRCapable: Bool { hasXDRPanel || (offersXDROnHDRMonitor && settings.allowXDR) }

    static let appleVendor = 0x0610
    public var hasHardwareBrightness: Bool { control == .apple || control == .ddc || control == .preview }

    /// The monitor answers DDC but keeps its values to itself, so Luna can't tell which controls it has.
    public var reportsNothing: Bool { ddcResponsive && !hasContrast && !hasVolume && input == nil }
    private var tryAll: Bool { ddcResponsive && settings.showAllControls }
    public var offersContrast: Bool { hasContrast || tryAll }
    public var offersVolume: Bool { hasVolume || tryAll }
    public var offersInput: Bool { hasInput || tryAll }
    public var showsVolume: Bool { offersVolume && settings.showVolume }

    public var zones: SliderZones {
        SliderZones(dimming: app.allowDimming, xdr: xdr && isXDRCapable)
    }

    /// Brightness as words for the panel and the indicator: "72%", "−40%" below zero, "221%" in XDR.
    public var brightnessLabel: String {
        if level.dim > 0 { return "−\(Int((level.dim * 100).rounded()))%" }
        if level.boost > 0 { return "\(Int((xdrMultiplier * 100).rounded()))%" }
        return "\(Int((level.brightness * 100).rounded()))%"
    }

    /// The symbol for the current brightness: a moon below zero, a small or full sun above.
    public var brightnessSymbol: String {
        level.dim > 0 ? "moon.fill" : level.boost > 0 || level.brightness >= 0.5 ? "sun.max.fill" : "sun.min.fill"
    }

    /// How much XDR multiplies the light: 1 at 100%, up to the panel's headroom (at most 3.2).
    public var xdrMultiplier: Double { 1 + level.boost * (min(edrHeadroom, 3.2) - 1) }

    /// The brightness slider's position, 0…1 along its track.
    public var position: Double { zones.position(of: level) }

    // MARK: Changing it

    public func setPosition(_ position: Double) {
        setLevel(zones.level(at: position))
    }

    /// Sets brightness. Changes made by the user (not auto brightness) are learned from.
    public func setLevel(_ newLevel: Level, byUser: Bool = true) {
        transition?.cancel()
        transition = nil
        update(newLevel)
        if byUser { onUserBrightness?(self) }
    }

    /// Glides to a level, for auto brightness and presets.
    public func animate(to target: Level, duration: Double = 1.2) {
        // Cleared at once: if there's nowhere to go (already at the target), a cancelled task left here would
        // keep blocking outside brightness changes.
        stopGlide()
        let start = level
        guard abs(start.signed - target.signed) > 0.004 else { return }
        let steps = max(1, Int(duration * 30))
        transition = Task { [weak self] in
            for step in 1...steps {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, let self else { return }
                let t = Double(step) / Double(steps)
                let eased = t * t * (3 - 2 * t)
                self.update(Level(signed: start.signed + (target.signed - start.signed) * eased))
            }
            // Done: changes from outside Luna (keys, Control Center) may reach the slider again.
            if !Task.isCancelled { self?.transition = nil }
        }
    }

    /// A glide is under way.
    var isAnimating: Bool { transition != nil }

    /// Stops a glide where it is (auto brightness switched off).
    public func stopGlide() {
        transition?.cancel()
        transition = nil
    }

    private func update(_ newLevel: Level) {
        var newLevel = newLevel
        if !(xdr && isXDRCapable) { newLevel.boost = 0 }
        if !app.allowDimming { newLevel.dim = 0 }
        level = newLevel
        settings.level = newLevel
        edits[VCP.brightness, default: 0] += 1
        applyBrightness()
    }

    public func setXDR(_ on: Bool) {
        guard isXDRCapable || !on else { return }
        if on == xdr { return }
        // A glide still running (auto brightness) would otherwise carry on to its old target.
        transition?.cancel()
        transition = nil
        if !on, level.boost > 0 { settings.lastBoost = level.boost }
        xdr = on
        settings.xdr = on
        if on {
            update(Level(brightness: 1, boost: max(settings.lastBoost, 0.1)))
        } else {
            update(Level(brightness: 1))
        }
    }

    public func setContrast(_ value: Double) {
        edits[VCP.contrast, default: 0] += 1
        contrast = value.clamped(to: 0...1)
        settings.baseContrast = linksContrast ? contrast / linkedContrastFactor : contrast
        writeDDC(VCP.contrast, contrast)
    }

    public func setVolume(_ value: Double) {
        edits[VCP.volume, default: 0] += 1
        volume = value.clamped(to: 0...1)
        settings.volume = volume
        if muted, volume > 0 { setMuted(false) }
        writeDDC(VCP.volume, volume)
    }

    public func setMuted(_ mute: Bool) {
        edits[VCP.mute, default: 0] += 1
        muted = mute
        if hasMute {
            ddc?.write(VCP.mute, value: mute ? 1 : 2)
        } else {
            writeDDC(VCP.volume, mute ? 0 : volume)
        }
    }

    public func selectInput(_ source: InputSource) {
        edits[VCP.inputSource, default: 0] += 1
        if settings.inputMethod == .lg {
            ddc?.write(VCP.lgInputSource, value: source.code, source: 0x50)
        } else {
            ddc?.write(VCP.inputSource, value: source.code)
            input = source.code
        }
    }

    // MARK: Settings

    /// Changes this display's settings and applies the result.
    public func updateSettings(_ change: (inout DisplaySettings) -> Void) {
        change(&settings)
        ddc?.timing = settings.slowDDC ? .slow : .normal
        applyBrightness()
    }

    /// Automatic, hardware or software control, from Settings.
    public func setMethod(_ method: ControlMethod) {
        settings.method = method
        switch method {
        case .software:
            control = .software
            applyBrightness()
        case .automatic, .hardware:
            if kind == .builtin || kind == .apple {
                control = AppleNative.canControl(id) ? .apple : .software
                applyBrightness()
            } else if ddc != nil {
                control = .ddc
                Task { await probe() }
            } else {
                // Launched with Software chosen, so no channel was looked for: look now.
                requestDDC?(self)
            }
        }
    }

    /// Dips the brightness so you can see the control working, then asks the monitor what it supports again.
    /// Returns a sentence for Settings.
    public func runTest() async -> String {
        let original = level
        let dipped = Level(brightness: max(0, original.brightness - 0.35))
        setLevel(dipped, byUser: false)
        let changesAfterDip = edits[VCP.brightness]
        try? await Task.sleep(for: .milliseconds(700))
        // Unless the brightness was changed meanwhile (even back to the dipped value), which then stands.
        if edits[VCP.brightness] == changesAfterDip { setLevel(original, byUser: false) }
        switch control {
        case .apple:
            guard ddc != nil else { return "Brightness is controlled by macOS, like the brightness keys." }
            await probe()
            let extras = [hasContrast ? "contrast" : nil, hasVolume ? "volume" : nil, input != nil ? "input" : nil]
                .compactMap { $0 }
            return "Brightness is controlled by macOS"
                + (extras.isEmpty ? "." : "; " + extras.joined(separator: ", ") + " over DDC.")
        case .software:
            return ddc == nil
                ? "Dimmed in software: this display has no DDC connection Luna can use."
                : "Dimmed in software. Choose Hardware under Advanced to keep trying DDC."
        case .preview:
            return "Preview display."
        case .ddc:
            await probe()
            guard control == .ddc else { return "The monitor didn't answer, so Luna dims it in software." }
            if reportsNothing {
                return
                    "The monitor hears DDC but doesn't report its settings. If the brightness dipped just now, hardware control works."
            }
            var parts = [
                hardwareConfirmed ? "brightness" : nil, hasContrast ? "contrast" : nil, hasVolume ? "volume" : nil,
                input != nil ? "input" : nil,
            ]
            .compactMap { $0 }
            if parts.isEmpty { parts = ["commands (it doesn't report values back)"] }
            return "The monitor answers to " + parts.joined(separator: ", ") + "."
        }
    }

    public func resetSettings() {
        transition?.cancel()
        transition = nil
        // XDR off properly first: the saved setting alone would leave the display boosted.
        if xdr { setXDR(false) }
        let keepLevel = level
        settings = DisplaySettings()
        settings.level = keepLevel
        ddc?.timing = .normal
        setMethod(.automatic)
    }

    // MARK: Applying it

    /// Contrast follows brightness only where Luna drives the backlight over DDC.
    private var linksContrast: Bool { settings.linkContrast && control == .ddc }

    /// Contrast follows brightness down to 60% of its normal value.
    private var linkedContrastFactor: Double { 0.6 + 0.4 * level.brightness }

    /// The brightness sent to the display: the level within this display's brightness range.
    public var hardwareBrightness: Double {
        settings.minBrightness + level.brightness * (settings.maxBrightness - settings.minBrightness)
    }

    public var dimMethod: Dimmer.Method {
        switch settings.dimMethod {
        case .gamma: .gamma
        case .overlay: .overlay
        case .automatic: kind == .virtual ? .overlay : .gamma
        }
    }

    /// Pushes the current state to the hardware and overlays again, e.g. after waking.
    public func reapply() {
        lastWrites.removeAll()
        applyBrightness()
        // Monitors can wake with their sound reset: put mute back too, the way it was done.
        if muted {
            if hasMute {
                ddc?.write(VCP.mute, value: 1)
            } else if hasVolume {
                writeDDC(VCP.volume, 0)
            }
        } else if hasVolume {
            writeDDC(VCP.volume, volume)
        }
    }

    func applyBrightness(hardware: Bool = true) {
        switch hardware ? control : .preview {
        case .apple:
            ownWriteUntil = Date().addingTimeInterval(0.5)
            AppleNative.setBrightness(hardwareBrightness, for: id)
        case .ddc:
            writeDDC(VCP.brightness, hardwareBrightness)
            if linksContrast, hasContrast, let base = settings.baseContrast {
                contrast = (base * linkedContrastFactor).clamped(to: 0...1)
                writeDDC(VCP.contrast, contrast)
            }
        case .software, .preview:
            break
        }
        if control != .preview {
            updateBoost()
            applySoftware()
        }
    }

    /// Dimming below 0% and the XDR lift share the colour table: one factor for both.
    private func applySoftware() {
        let factor = SoftwareDimming.factor(level, hardware: control != .software) * gammaBoost
        Dimmer.shared.set(factor, for: id, method: dimMethod)
    }

    struct BoostInputs: Equatable {
        var multiplier: Double
        var headroom: Double
        var method: Dimmer.Method

        var needsTrigger: Bool { headroom < multiplier - 0.05 }
        var gammaFactor: Double { headroom > 1.05 ? pow(min(multiplier, headroom), 1 / 2.2) : 1 }
    }

    @ObservationIgnored private var boostScreen: NSScreen?
    @ObservationIgnored private var boostInputs: BoostInputs?
    @ObservationIgnored private var boostObservers: [(NotificationCenter, NSObjectProtocol)] = []

    /// XDR: brighter than 100% by lifting the display's colour table into its HDR headroom. The table is applied
    /// by the display pipeline after macOS has composited everything, so the boost holds through Space swipes,
    /// Mission Control and full-screen video (Netflix), which an overlay can't reach. Displays without a
    /// colour table (AirPlay, DisplayLink) fall back to the multiply overlay.
    private func updateBoost(on cachedScreen: NSScreen? = nil) {
        guard xdr, isXDRCapable, level.boost > 0.001,
            let screen = cachedScreen ?? NSScreen.with(displayID: id)
        else {
            stopBoost()
            return
        }
        // Past ~3.2× highlights clip and colours wash out, even where the panel has more headroom.
        let multiplier = xdrMultiplier
        let inputs = BoostInputs(
            multiplier: multiplier, headroom: Double(screen.maximumExtendedDynamicRangeColorComponentValue),
            method: dimMethod)
        boostScreen = screen
        boostInputs = inputs
        watchBoostEvents()

        guard dimMethod == .gamma, Dimmer.shared.hasColourTable(id) else {
            gammaBoost = 1
            if let edr {
                edr.multiplier = multiplier
            } else {
                edr = EDROverlay(screen: screen, multiplier: multiplier)
            }
            return
        }
        edr?.close()
        edr = nil

        // An XDR panel opens its headroom while HDR content is on screen, as far as that content asks for: the
        // trigger is that content.
        if inputs.needsTrigger, edrTrigger == nil {
            edrTrigger = EDRTrigger(
                screen: screen, value: multiplier, avoidingCorner: app.roundedCorners ? app.cornerRadius * 1.6 : 0)
        }
        edrTrigger?.value = multiplier
        // updateBoost runs when an input changed (headroom too): draw the trigger again in case that's why.
        edrTrigger?.refresh()
        // The table works on gamma-encoded values, so the lift for a given gain in light is its 2.2th root.
        gammaBoost = inputs.gammaFactor
        startBoostWatch()
    }

    /// macOS resets colour tables now and then (waking, display changes, some full-screen video) and the
    /// headroom moves with the backlight; checking every second brings a lost boost back within a moment.
    private func startBoostWatch() {
        guard boostWatch == nil else { return }
        boostWatch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true, block: boostWatchTick(for: self))
        boostWatch?.tolerance = 0.1
    }

    private func watchBoostEvents() {
        guard boostObservers.isEmpty else { return }
        boostObservers = Self.observeBoostEnvironment { [weak self] in
            self?.refreshBoost(environmentChanged: true)
        }
    }

    /// Separate notification wiring from display I/O so thread hops and event coverage can be tested.
    static func observeBoostEnvironment(
        center: NotificationCenter = .default, workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
        refresh: @escaping @MainActor @Sendable () -> Void
    ) -> [(NotificationCenter, NSObjectProtocol)] {
        let events: [(NotificationCenter, Notification.Name)] = [
            (center, NSApplication.didChangeScreenParametersNotification),
            (workspace, NSWorkspace.didWakeNotification),
            (workspace, NSWorkspace.screensDidWakeNotification),
            (workspace, NSWorkspace.activeSpaceDidChangeNotification),
        ]
        return events.map { center, name in
            let observer = center.addObserver(
                forName: name, object: nil, queue: nil, using: boostEnvironmentChanged(refresh: refresh))
            return (center, observer)
        }
    }

    fileprivate func refreshBoost(environmentChanged: Bool = false) {
        // A callback already queued before detach/stop must not recreate a boost on a removed display.
        guard boostInputs != nil else { return }
        let before = gammaBoost
        if environmentChanged {
            // AppKit posts the screen-parameters notification when current EDR headroom changes too.
            boostScreen = nil
            updateBoost()
            if let screen = boostScreen {
                edr?.move(to: screen)
                edrTrigger?.move(to: screen)
            }
        } else if let screen = boostScreen {
            let inputs = BoostInputs(
                multiplier: xdrMultiplier, headroom: Double(screen.maximumExtendedDynamicRangeColorComponentValue),
                method: dimMethod)
            if inputs != boostInputs || (inputs.needsTrigger && edrTrigger == nil && edr == nil) {
                updateBoost(on: screen)
            }
        }
        if abs(gammaBoost - before) > 0.001 {
            applySoftware()
        } else {
            Dimmer.shared.restoreIfReset(id)
        }
    }

    private func stopBoost() {
        boostWatch?.invalidate()
        boostWatch = nil
        for (center, observer) in boostObservers { center.removeObserver(observer) }
        boostObservers.removeAll()
        boostScreen = nil
        boostInputs = nil
        edrTrigger?.close()
        edrTrigger = nil
        edr?.close()
        edr = nil
        gammaBoost = 1
    }

    /// Brightness goes over DDC only when DDC drives the backlight. Volume, contrast and input go whenever the
    /// monitor has a channel, whatever controls its brightness (macOS, or software dimming).
    ///
    /// The same value again within a second is skipped, unless that write failed; after a second it goes out
    /// again anyway, in case the monitor's own buttons changed it meanwhile. `reapply` (waking) always writes.
    private func writeDDC(_ vcp: UInt8, _ fraction: Double, force: Bool = false) {
        guard let ddc, vcp != VCP.brightness || control == .ddc else { return }
        let maximum = Double(ddcMaximum[vcp] ?? 100)
        let value = UInt16((fraction.clamped(to: 0...1) * maximum).rounded())
        let now = Date()
        if !force, let last = lastWrites[vcp], last.value == value, now.timeIntervalSince(last.at) < 1,
            !ddc.lastWriteFailed(vcp)
        {
            return
        }
        lastWrites[vcp] = (value, now)
        ddc.write(vcp, value: value)
    }

    /// The built-in or Apple display's brightness changed outside Luna (keys, Control Center, ambient light).
    func systemBrightnessChanged(_ value: Double) {
        guard transition == nil, level.dim == 0, level.boost == 0, Date() > ownWriteUntil else { return }
        let range = settings.maxBrightness - settings.minBrightness
        level = Level(brightness: range > 0 ? (value - settings.minBrightness) / range : value)
        settings.level = level
    }

    func detach() {
        transition?.cancel()
        stopBoost()
        Dimmer.shared.reset(id)
    }

    func screenChanged() {
        guard let screen = NSScreen.with(displayID: id) else { return }
        edrHeadroom = Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
        edr?.move(to: screen)
        edrTrigger?.move(to: screen)
    }

    // MARK: Finding out what the monitor can do

    /// Reads the monitor's current values over DDC. A monitor that answers nothing is dimmed in software
    /// instead (unless Settings says to keep trying hardware).
    func probe() async {
        guard let ddc, control != .preview else { return }
        // Over DDC, brightness too; for displays macOS or software dims, only the extras.
        let ddcBrightness = control == .ddc
        probing = true
        defer { probing = false }
        let editsBefore = edits
        func untouched(_ vcp: UInt8) -> Bool { edits[vcp] == editsBefore[vcp] }

        var responsive = false
        var brightnessReply = DDCPacket.Reply.invalid
        func read(_ vcp: UInt8) async -> (current: Double, maximum: UInt16)? {
            let reply = await ddc.read(vcp)
            if reply != .invalid { responsive = true }
            if vcp == VCP.brightness { brightnessReply = reply }
            guard case let .value(current, maximum) = reply, maximum > 0 else { return nil }
            ddcMaximum[vcp] = maximum
            return (Double(current) / Double(maximum), maximum)
        }

        let brightness = ddcBrightness ? await read(VCP.brightness) : nil
        hardwareConfirmed = brightness != nil || control == .apple
        if let brightness, untouched(VCP.brightness), level.dim == 0, level.boost == 0 {
            let range = settings.maxBrightness - settings.minBrightness
            let normal = range > 0 ? (brightness.current - settings.minBrightness) / range : brightness.current
            level = Level(brightness: normal)
            settings.level = level
        }
        if let contrast = await read(VCP.contrast) {
            hasContrast = true
            if untouched(VCP.contrast) { self.contrast = contrast.current }
            if settings.baseContrast == nil {
                settings.baseContrast = linksContrast ? contrast.current / linkedContrastFactor : contrast.current
            }
        }
        if let volume = await read(VCP.volume) {
            hasVolume = true
            // Without a mute command Luna mutes by setting the volume to 0, so while muted that 0 isn't the
            // volume to come back to.
            let fakeMuted = muted && !hasMute
            if untouched(VCP.volume), !fakeMuted { self.volume = volume.current }
        }
        let muteReply = await ddc.read(VCP.mute)
        if case let .value(current, _) = muteReply {
            hasMute = true
            if untouched(VCP.mute) { muted = current == 1 }
        }
        let inputReply = await ddc.read(VCP.inputSource)
        if case let .value(current, _) = inputReply, untouched(VCP.inputSource) {
            input = current & 0xFF
        } else if inputReply == .unsupported, untouched(VCP.inputSource) {
            // It says it has no input control (now): an input it reported before no longer counts.
            input = nil
        }
        if muteReply != .invalid || inputReply != .invalid { responsive = true }
        ddcResponsive = responsive

        let answered = brightness != nil || hasContrast || hasVolume || hasMute || input != nil
        // Many monitors switch inputs without reporting the current one, so any answer offers Input, unless the
        // monitor says outright that it has no input control.
        hasInput = input != nil || (answered && inputReply != .unsupported)
        // What the monitor reports now is what it has: the next write goes out even if Luna sent it before.
        lastWrites.removeAll()
        // A monitor that doesn't answer at all is dimmed in software, and so is one that says outright it has
        // no brightness control (its volume or input may still work over DDC). One that answers with null
        // messages keeps hardware control: those usually obey writes even though they won't report values.
        if settings.method == .automatic, control == .ddc, !responsive || brightnessReply == .unsupported {
            control = .software
        }
        let found = [
            brightness.map { "brightness \(Int($0.current * 100))% of \($0.maximum)" }, hasContrast ? "contrast" : nil,
            hasVolume ? "volume" : nil, hasMute ? "mute" : nil,
            input.flatMap(InputSource.name(for:)).map { "input \($0)" },
        ].compactMap { $0 }
        let summary =
            !found.isEmpty
            ? found.joined(separator: ", ")
            : responsive ? "null messages (it hears DDC but doesn't report values)" : "nothing"
        NSLog("Luna: %@ answered DDC with %@; brightness via %@", name, summary, control.label)
        applyBrightness()
    }
}

// macOS can deliver these on its own thread. Construct the callbacks outside the main actor, then hop.
nonisolated private func boostWatchTick(for display: Display) -> @Sendable (Timer) -> Void {
    { [weak display] _ in
        Task { @MainActor in display?.refreshBoost() }
    }
}

nonisolated private func boostEnvironmentChanged(
    refresh: @escaping @MainActor @Sendable () -> Void
) -> @Sendable (Notification) -> Void {
    { _ in
        Task { @MainActor in refresh() }
    }
}
