import CoreGraphics
import CoreLocation
import Foundation

/// Auto brightness. "Match Mac" follows the built-in display (which follows the room's light); "Sun"
/// follows daylight where you are. Either way, adjusting a display yourself teaches it: its curve learns
/// that point, so next time it lands where you like it.
@MainActor
public final class AutoBrightness {
    private unowned let controller: DisplayController
    private var timer: Timer?
    /// Adjustments waiting to be learned, by display. Each knows its generation, so a finished task clears
    /// only its own entry, never a newer adjustment's.
    private var learnTasks: [CGDirectDisplayID: (generation: Int, task: Task<Void, Never>)] = [:]
    private var learnGeneration = 0
    private var location: LocationProvider?
    /// The mode `update` last armed, so a change of mode can drop adjustments made in the old one.
    private var armedMode: AutoMode?
    /// How long after the last slider move an adjustment is learned (shorter in tests).
    var learnDelay: Duration = .seconds(1.5)

    init(controller: DisplayController) {
        self.controller = controller
    }

    private var settings: AppSettings { controller.settings }

    /// Re-arms for the current mode and displays. Safe to call often.
    public func update() {
        timer?.invalidate()
        timer = nil
        // An adjustment still waiting to be learned belongs to the mode it was made in.
        if armedMode != settings.autoMode { cancelLearning() }
        armedMode = settings.autoMode
        // Switched off: a glide on its way to the last target stops where it is.
        if settings.autoMode == .off {
            for display in controller.displays { display.stopGlide() }
        }
        guard !controller.isPreview else { return }

        switch settings.autoMode {
        case .off:
            break
        case .sync:
            // DisplayController observes the source and calls `sourceChanged`.
            if let source = controller.syncSource, let value = AppleNative.brightness(source.id) {
                follow(source: value)
            }
        case .sun:
            ensureLocation()
            followSun()
            timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.followSun() }
            }
            // The sun moves slowly: let macOS fold this wakeup in with others.
            timer?.tolerance = 12
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// The display "Match Mac" follows changed brightness.
    func sourceChanged(_ value: Double) {
        guard settings.autoMode == .sync else { return }
        follow(source: value)
    }

    /// The input the curves map from right now: the source display's brightness, or daylight.
    public var currentInput: Double? {
        switch settings.autoMode {
        case .off: nil
        case .sync: controller.syncSource.flatMap { AppleNative.brightness($0.id) }
        case .sun: settings.location.map { Solar.daylight(at: Date(), latitude: $0.latitude, longitude: $0.longitude) }
        }
    }

    private func targets() -> [Display] {
        let source = settings.autoMode == .sync ? controller.syncSource : nil
        // A display pushed into XDR or dimmed below 0% was put there on purpose; leave it be. So is one just
        // adjusted, until that adjustment is learned.
        return controller.displays.filter {
            $0 !== source && $0.level.dim == 0 && $0.level.boost == 0 && !isHolding($0.id)
        }
    }

    private func follow(source value: Double) {
        for display in targets() {
            display.animate(to: Level(brightness: display.settings.syncCurve.value(at: value)), duration: 0.5)
        }
    }

    private func followSun() {
        guard let daylight = currentInput else { return }
        for display in targets() {
            display.animate(to: Level(brightness: display.settings.sunCurve.value(at: daylight)), duration: 2.5)
        }
    }

    /// The user moved a slider: once they stop, remember where they put it, for the mode and the light at the
    /// moment they moved it.
    func userAdjusted(_ display: Display) {
        let mode = settings.autoMode
        guard mode != .off, display !== controller.syncSource || mode == .sun else { return }
        let id = display.id
        learnTasks[id]?.task.cancel()
        learnTasks[id] = nil
        // Below 0% or in XDR is a choice auto brightness leaves alone, not a point on its curve.
        guard let input = currentInput, display.level.dim == 0, display.level.boost == 0 else { return }
        let chosen = display.level.brightness
        learnGeneration += 1
        let generation = learnGeneration
        let task = Task { [weak self, weak display, learnDelay] in
            try? await Task.sleep(for: learnDelay)
            guard let self else { return }
            // Learned or not, the display is auto brightness's again (even if it was unplugged meanwhile and
            // comes back as a new object with the same id).
            if self.learnTasks[id]?.generation == generation { self.learnTasks[id] = nil }
            guard !Task.isCancelled, let display, self.settings.autoMode == mode,
                self.controller.displays.contains(where: { $0 === display })
            else { return }
            switch mode {
            case .sync: display.settings.syncCurve.learn(x: input, y: chosen)
            case .sun: display.settings.sunCurve.learn(x: input, y: chosen)
            case .off: break
            }
        }
        learnTasks[id] = (generation, task)
    }

    /// An adjustment to this display is waiting to be learned, so auto brightness leaves it alone.
    func isHolding(_ id: CGDirectDisplayID) -> Bool { learnTasks[id] != nil }

    private func cancelLearning() {
        for entry in learnTasks.values { entry.task.cancel() }
        learnTasks.removeAll()
    }

    /// Settings › Forget my adjustments: every display's curves back to the defaults, including adjustments
    /// still waiting to be learned.
    public func forgetAdjustments() {
        cancelLearning()
        controller.store.forgetLearnedCurves()
        for display in controller.displays {
            display.updateSettings {
                $0.syncCurve = DisplaySettings().syncCurve
                $0.sunCurve = DisplaySettings().sunCurve
            }
        }
        update()
    }

    // MARK: Location

    /// Sun mode starts from the time-zone guess. macOS is asked for the real location only when you click
    /// "Use my location"; if you've already allowed it, Luna uses it without asking again.
    private func ensureLocation() {
        refreshApproximateLocation()
        if settings.location?.approximate == true, LocationProvider.isAuthorized { requestLocation() }
    }

    /// Without real location the guess follows the Mac's time zone, so it's right again after travelling.
    func refreshApproximateLocation(timeZone: TimeZone = .current) {
        guard settings.location?.approximate ?? true else { return }
        let guess = Self.approximateLocation(timeZone: timeZone)
        if settings.location != guess { settings.location = guess }
    }

    /// Asks macOS where the Mac is (once; it's remembered). Without permission Luna keeps the guess.
    public func requestLocation() {
        if location == nil { location = LocationProvider() }
        location?.request { [weak self] coordinate in
            guard let self, let coordinate else { return }
            self.settings.location = SavedLocation(
                latitude: coordinate.latitude, longitude: coordinate.longitude, approximate: false)
            if self.settings.autoMode == .sun { self.followSun() }
        }
    }

    /// A guess from the time zone: the main city of the Mac's zone, from the table of zones macOS ships
    /// (zone.tab), which puts sunrise and sunset within minutes in most places. For a zone not in the table,
    /// longitude from its offset and a temperate latitude in the right hemisphere.
    nonisolated public static func approximateLocation(timeZone: TimeZone = .current, date: Date = Date())
        -> SavedLocation
    {
        if let city = TimeZoneCities.shared.coordinates(for: timeZone.identifier) {
            return SavedLocation(latitude: city.latitude, longitude: city.longitude, approximate: true)
        }
        let standardOffset = Double(timeZone.secondsFromGMT(for: date)) - timeZone.daylightSavingTimeOffset(for: date)
        // Wrapped, not clamped: +14 h (Line Islands) is the same meridian as −10 h.
        var longitude = (standardOffset / 3600 * 15).truncatingRemainder(dividingBy: 360)
        if longitude > 180 { longitude -= 360 }
        if longitude < -180 { longitude += 360 }
        let southern = [
            "Australia/", "Pacific/Auckland", "America/Argentina", "America/Sao_Paulo", "America/Santiago",
            "Africa/Johannesburg", "America/Montevideo", "Antarctica/",
        ]
        let latitude = southern.contains { timeZone.identifier.hasPrefix($0) } ? -34.0 : 40.0
        return SavedLocation(latitude: latitude, longitude: longitude, approximate: true)
    }
}

/// Where each time zone's main city is, from the zone table that comes with macOS
/// (`/usr/share/zoneinfo/zone.tab`: country, ISO 6709 coordinates, zone name).
final class TimeZoneCities: Sendable {
    static let shared = TimeZoneCities()

    private let cities: [String: (latitude: Double, longitude: Double)]
    /// Old names and the zones they now stand for (`L America/Los_Angeles US/Pacific` in tzdata.zi).
    private let links: [String: String]

    init(
        path: String = "/usr/share/zoneinfo/zone.tab", linksPath: String = "/usr/share/zoneinfo/tzdata.zi"
    ) {
        cities = Self.parse((try? String(contentsOfFile: path, encoding: .utf8)) ?? "")
        links = Self.parseLinks((try? String(contentsOfFile: linksPath, encoding: .utf8)) ?? "")
    }

    func coordinates(for identifier: String) -> (latitude: Double, longitude: Double)? {
        var name = identifier
        // Links normally point straight at a zone; a few hops at most, in case one points at another link.
        for _ in 0..<4 {
            if let city = cities[name] { return city }
            guard let target = links[name] else { return nil }
            name = target
        }
        return nil
    }

    static func parseLinks(_ text: String) -> [String: String] {
        var links: [String: String] = [:]
        for line in text.split(separator: "\n") where line.hasPrefix("L ") {
            let fields = line.split(separator: " ")
            if fields.count >= 3 { links[String(fields[2])] = String(fields[1]) }
        }
        return links
    }

    static func parse(_ text: String) -> [String: (latitude: Double, longitude: Double)] {
        var cities: [String: (latitude: Double, longitude: Double)] = [:]
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 3, let coordinates = iso6709(fields[1]) else { continue }
            cities[String(fields[2])] = coordinates
        }
        return cities
    }

    /// `+4024-00341` or `+340308-1181434`: ±DDMM[SS] latitude, then ±DDDMM[SS] longitude.
    static func iso6709(_ text: Substring) -> (latitude: Double, longitude: Double)? {
        guard let split = text.dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }) else { return nil }
        guard let latitude = angle(text[..<split], degreeDigits: 2),
            let longitude = angle(text[split...], degreeDigits: 3)
        else { return nil }
        return (latitude, longitude)
    }

    private static func angle(_ text: Substring, degreeDigits: Int) -> Double? {
        guard let sign = text.first, sign == "+" || sign == "-" else { return nil }
        let digits = Array(text.dropFirst())
        guard digits.count == degreeDigits + 2 || digits.count == degreeDigits + 4, digits.allSatisfy(\.isNumber)
        else { return nil }
        func number(_ range: Range<Int>) -> Double { Double(String(digits[range])) ?? 0 }
        var value = number(0..<degreeDigits) + number(degreeDigits..<degreeDigits + 2) / 60
        if digits.count == degreeDigits + 4 { value += number(degreeDigits + 2..<degreeDigits + 4) / 3600 }
        return sign == "-" ? -value : value
    }
}

/// One-shot location lookup.
@MainActor
final class LocationProvider: NSObject, CLLocationManagerDelegate {
    /// Location access was granted before, so asking for the position shows no prompt.
    static var isAuthorized: Bool {
        switch CLLocationManager().authorizationStatus {
        case .authorizedAlways, .authorized: true
        default: false
        }
    }

    private let manager = CLLocationManager()
    private var completion: ((CLLocationCoordinate2D?) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyReduced
    }

    func request(_ completion: @escaping (CLLocationCoordinate2D?) -> Void) {
        self.completion = completion
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .denied, .restricted: finish(nil)
        default: manager.requestLocation()
        }
    }

    private func finish(_ coordinate: CLLocationCoordinate2D?) {
        completion?(coordinate)
        completion = nil
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            switch status {
            case .notDetermined: break
            case .denied, .restricted: self.finish(nil)
            default: self.manager.requestLocation()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let coordinate = locations.last?.coordinate
        Task { @MainActor in self.finish(coordinate) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        Task { @MainActor in self.finish(nil) }
    }
}
