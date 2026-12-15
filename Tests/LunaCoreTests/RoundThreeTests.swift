import CoreGraphics
import Foundation
import Testing

@testable import LunaCore

/// Regression tests for the third review round (Codex's audit, 2026-12): each names the finding it covers.
@Suite struct RoundThreeTests {
    @Test @MainActor func finding1QuitRetainsOnlyDisplaysItCouldNotRestore() {
        let defaults = Fixtures.defaults()
        let settings = AppSettings(defaults: defaults)
        let controller = DisplayController(
            settings: settings, store: DisplayStore(defaults: defaults),
            preview: [
                PreviewDisplay(name: "Primary", kind: .builtin, brightness: 0.7),
                PreviewDisplay(name: "Unresponsive", kind: .external, brightness: 0.5),
                PreviewDisplay(name: "Responsive", kind: .external, brightness: 0.5),
            ])
        let unresponsive = controller.displays[1]
        let responsive = controller.displays[2]
        controller.canSwitchDisplays = true
        var restoreAttempts: [CGDirectDisplayID] = []
        controller.setDisplayEnabled = { enabled, id in
            if !enabled { return true }
            restoreAttempts.append(id)
            return id == responsive.id
        }

        controller.turnOff(unresponsive)
        controller.turnOff(responsive)
        #expect(Set(controller.disabled.map(\.id)) == Set([unresponsive.id, responsive.id]))
        controller.stop()

        #expect(restoreAttempts.count == 2)
        #expect(Set(restoreAttempts) == Set([unresponsive.id, responsive.id]))
        #expect(controller.disabled.map(\.id) == [unresponsive.id])
        #expect(settings.disabledDisplays == [unresponsive.id])
        #expect(AppSettings(defaults: defaults).disabledDisplays == [unresponsive.id])
    }

    @Test @MainActor func launchRetriesADisplayThatWontComeBackForThreeLaunchesThenGivesUp() {
        let defaults = Fixtures.defaults()
        AppSettings(defaults: defaults).disabledDisplays = [7, 8]
        var rows: [[CGDirectDisplayID]] = []
        for _ in 0..<4 {
            // A fresh launch: display 7 never comes back, display 8 comes back on the second launch.
            let settings = AppSettings(defaults: defaults)
            let controller = DisplayController(
                settings: settings, store: DisplayStore(defaults: defaults), preview: [])
            var launch = 0
            controller.setDisplayEnabled = { _, id in
                launch = rows.count
                return id == 8 && launch >= 1
            }
            controller.restoreDisplaysTurnedOff()
            rows.append(controller.disabled.map(\.id))
        }
        #expect(rows == [[7, 8], [7], [], []])
        #expect(AppSettings(defaults: defaults).disabledDisplays.isEmpty)
        #expect(AppSettings(defaults: defaults).failedRestores.isEmpty)
    }

    @Test @MainActor func gateG1ARecoveredDisplayStartsANewRetryCount() {
        let defaults = Fixtures.defaults()
        let settings = AppSettings(defaults: defaults)
        // Display 1001 failed to come back at two launches, then the user's Turn On worked.
        settings.disabledDisplays = [1001]
        settings.failedRestores = [1001, 1001]
        let controller = DisplayController(
            settings: settings, store: DisplayStore(defaults: defaults),
            preview: [
                PreviewDisplay(name: "Primary", kind: .builtin, brightness: 0.7),
                PreviewDisplay(name: "Monitor", kind: .external, brightness: 0.5),
            ])
        controller.canSwitchDisplays = true
        var comesBack = true
        controller.setDisplayEnabled = { enabled, _ in enabled ? comesBack : true }
        #expect(controller.turnOn(DisabledDisplay(id: 1001, name: "Display")))
        #expect(settings.failedRestores.isEmpty)

        // A new incident: turned off again, and it won't come back at quit or at the next launch.
        controller.turnOff(controller.displays[1])
        comesBack = false
        controller.stop()
        #expect(settings.disabledDisplays == [1001])

        let relaunched = DisplayController(
            settings: AppSettings(defaults: defaults), store: DisplayStore(defaults: defaults), preview: [])
        relaunched.setDisplayEnabled = { _, _ in false }
        relaunched.restoreDisplaysTurnedOff()
        #expect(relaunched.disabled.map(\.id) == [1001])
        #expect(relaunched.settings.failedRestores == [1001])
    }

    @Test @MainActor func gateG2ShortcutsStayReadableByOlderLunasAndSkipUnknownActions() throws {
        let defaults = Fixtures.defaults()
        let settings = AppSettings(defaults: defaults)
        let brighter = KeyCombo(keyCode: 7, modifiers: 256)
        let open = KeyCombo(keyCode: 46, modifiers: 2304)
        settings.setShortcut(brighter, for: .brightnessUp)
        settings.setShortcut(open, for: .openPanel)

        // 0.1.59 decodes "shortcuts" strictly as [ShortcutAction: KeyCombo] over its four actions.
        let legacyData = try #require(defaults.data(forKey: "shortcuts"))
        let legacy = try JSONDecoder().decode([LegacyShortcutAction: KeyCombo].self, from: legacyData)
        #expect(legacy == [.brightnessUp: brighter])
        #expect(AppSettings(defaults: defaults).shortcuts == [.brightnessUp: brighter, .openPanel: open])

        // A future version's action, in either entry, is skipped; the rest still load.
        let future = try JSONSerialization.data(withJSONObject: [
            "brightnessUp", ["keyCode": 7, "modifiers": 256], "dimTheMoon", ["keyCode": 9, "modifiers": 256],
        ])
        defaults.set(future, forKey: "shortcuts")
        let more = try JSONSerialization.data(withJSONObject: [
            "openPanel": ["keyCode": 46, "modifiers": 2304], "somethingNew": ["keyCode": 1, "modifiers": 256],
        ])
        defaults.set(more, forKey: "moreShortcuts")
        #expect(AppSettings(defaults: defaults).shortcuts == [.brightnessUp: brighter, .openPanel: open])

        // An older Luna gave Open Luna's keys to Brighter meanwhile: Brighter keeps them.
        let taken = try JSONEncoder().encode([LegacyShortcutAction.brightnessUp: open])
        defaults.set(taken, forKey: "shortcuts")
        #expect(AppSettings(defaults: defaults).shortcuts == [.brightnessUp: open])
    }

    @Test @MainActor func gateG3LearningKeepsTheUsersChoiceWhenAutoMovesMeanwhile() async throws {
        let (controller, displays) = Fixtures.controller([(.external, .preview)])
        let display = displays[0]
        let auto = try #require(controller.auto)
        auto.learnDelay = .milliseconds(40)
        controller.settings.location = SavedLocation(latitude: 0, longitude: 0, approximate: false)
        controller.settings.autoMode = .sun
        auto.update()
        let input = try #require(auto.currentInput)

        display.setLevel(Level(brightness: 0.18))
        // Something else moves it before the adjustment is learned (the panel's own glide, say).
        display.setLevel(Level(brightness: 0.76), byUser: false)

        #expect(
            await Fixtures.eventually(timeout: 3) {
                abs(display.settings.sunCurve.value(at: input) - 0.18) < 0.01
            })
    }

    @Test @MainActor func gateN1AnUnpluggedDisplayIsntHeldBackWhenItReturns() async throws {
        let (controller, displays) = Fixtures.controller([(.external, .preview)])
        let auto = try #require(controller.auto)
        auto.learnDelay = .milliseconds(30)
        controller.settings.location = SavedLocation(latitude: 0, longitude: 0, approximate: false)
        controller.settings.autoMode = .sun
        auto.update()
        let id = displays[0].id

        displays[0].setLevel(Level(brightness: 0.18))
        #expect(auto.isHolding(id))
        // Unplugged while its adjustment waits, and gone for good as an object.
        controller.setDisplaysForTesting([])
        #expect(await Fixtures.eventually(timeout: 3) { !auto.isHolding(id) })
    }

    @Test @MainActor func gateN1AnOlderAdjustmentNeverReleasesANewerOne() async throws {
        let (controller, displays) = Fixtures.controller([(.external, .preview)])
        let auto = try #require(controller.auto)
        auto.learnDelay = .seconds(1)
        controller.settings.location = SavedLocation(latitude: 0, longitude: 0, approximate: false)
        controller.settings.autoMode = .sun
        auto.update()

        displays[0].setLevel(Level(brightness: 0.3))
        // The second adjustment cancels the first, whose task wakes at once and finishes; the second still waits.
        displays[0].setLevel(Level(brightness: 0.4))
        try await Task.sleep(for: .milliseconds(100))
        #expect(auto.isHolding(displays[0].id))
        #expect(await Fixtures.eventually(timeout: 5) { !auto.isHolding(displays[0].id) })
        #expect(abs(displays[0].settings.sunCurve.value(at: try #require(auto.currentInput)) - 0.4) < 0.01)
    }

    @Test @MainActor func gateG4ASameValueGoesOutAgainAfterAFailedWrite() async {
        let transport = FakeTransport(values: [VCP.brightness: (51, 100)])
        let (display, channel) = makeDDCDisplay(transport: transport, id: 0xF003_0004)
        display.setLevel(Level(brightness: 0.51), byUser: false)
        _ = await channel.read(VCP.brightness)

        transport.failWrites = true
        display.setLevel(Level(brightness: 0.6), byUser: false)
        _ = await channel.read(VCP.brightness)
        #expect(channel.lastWriteFailed(VCP.brightness))

        transport.failWrites = false
        let before = transport.writes.count
        display.setLevel(Level(brightness: 0.6), byUser: false)
        _ = await channel.read(VCP.brightness)
        let retried = transport.writes.dropFirst(before).filter { $0.vcp == VCP.brightness }.map(\.value)
        #expect(retried == [60, 60])
        #expect(!channel.lastWriteFailed(VCP.brightness))
    }

    @Test @MainActor func gateG5AnInputTheMonitorNowRefusesIsForgotten() async {
        let transport = FakeTransport(values: [
            VCP.brightness: (55, 100), VCP.volume: (20, 100), VCP.inputSource: (15, 0x12),
        ])
        let (display, _) = makeDDCDisplay(transport: transport, id: 0xF003_0005)
        await display.probe()
        #expect(display.input == 15 && display.offersInput)

        transport.unsupported.insert(VCP.inputSource)
        await display.probe()
        #expect(display.input == nil)
        #expect(!display.offersInput)
    }

    @Test(arguments: [
        ("US/Pacific", "America/Los_Angeles"), ("Asia/Calcutta", "Asia/Kolkata"),
        ("Canada/Yukon", "America/Whitehorse"), ("Chile/Continental", "America/Santiago"),
    ])
    func gateG6OldZoneNamesUseTheirZonesCity(alias: String, zone: String) throws {
        let old = AutoBrightness.approximateLocation(timeZone: try #require(TimeZone(identifier: alias)))
        let current = AutoBrightness.approximateLocation(timeZone: try #require(TimeZone(identifier: zone)))
        #expect(old == current)
    }

    @Test func gateG7TheDaysPeakChangesSmoothlyAsTheNoonSunCrossesTheHorizon() {
        // Peak daylight near noon on consecutive days around the end of polar night at 67° N.
        let start = Date(timeIntervalSince1970: 1_767_139_200)  // 2025-12-31 00:00 UTC
        var peaks: [Double] = []
        for day in 0..<14 {
            let noon = start.addingTimeInterval(Double(day) * 86400 + 11 * 3600)
            peaks.append(
                (0...120).map {
                    Solar.daylight(at: noon.addingTimeInterval(Double($0) * 60), latitude: 67, longitude: 0)
                }.max() ?? 0)
        }
        #expect(zip(peaks, peaks.dropFirst()).allSatisfy { abs($1 - $0) < 0.08 })
        #expect(peaks.last! > 0.99)
    }

    @Test @MainActor func finding13FailedTurnOffKeepsGlideAndLevel() async {
        let (controller, displays) = Fixtures.controller([(.builtin, .preview), (.external, .preview)])
        let display = displays[1]
        controller.canSwitchDisplays = true
        var attempts: [CGDirectDisplayID] = []
        controller.setDisplayEnabled = { enabled, id in
            #expect(!enabled)
            attempts.append(id)
            return false
        }
        let initial = Level(brightness: 0.7)
        let target = Level(brightness: 0.2)
        display.setLevel(initial, byUser: false)
        display.animate(to: target, duration: 0.1)
        defer { display.stopGlide() }

        controller.turnOff(display)

        #expect(attempts == [display.id])
        #expect(controller.displays.contains { $0 === display })
        #expect(controller.disabled.isEmpty)
        #expect(controller.settings.disabledDisplays.isEmpty)
        #expect(display.level == initial)
        #expect(display.isAnimating)
        #expect(await Fixtures.eventually(timeout: 3) { abs(display.level.brightness - target.brightness) < 1e-9 })
    }

    @Test @MainActor func finding2GroupBrightnessUsesOneScaleAcrossSDRAndXDR() {
        let (controller, displays) = Fixtures.controller([
            (.builtin, .preview), (.external, .preview), (.apple, .preview),
        ])
        let xdrDisplay = displays[0]
        xdrDisplay.edrHeadroom = 3
        xdrDisplay.setXDR(true)
        #expect(xdrDisplay.level.boost > 0)

        let groupTarget = Level(brightness: 0.85)
        controller.setGroupLevel(groupTarget)
        #expect(displays.allSatisfy { $0.level == groupTarget })

        for display in displays { display.setLevel(Level(brightness: 0.5), byUser: false) }
        #expect(controller.groupLevel == Level(brightness: 0.5))

        controller.setGroupLevel(Level(brightness: 1, boost: 0.5))
        #expect(displays.allSatisfy { $0.level == Level(brightness: 1) })
    }

    @Test @MainActor func finding2GroupAverageCapsEachBoostAndCanDimBelowZero() {
        let (controller, displays) = Fixtures.controller([
            (.builtin, .preview), (.external, .preview), (.apple, .preview),
        ])
        let xdrDisplay = displays[0]
        xdrDisplay.edrHeadroom = 3
        xdrDisplay.setXDR(true)
        xdrDisplay.setLevel(Level(brightness: 1, boost: 0.6), byUser: false)
        displays[1].setLevel(Level(brightness: 0.5), byUser: false)
        displays[2].setLevel(Level(dim: 0.3, brightness: 0), byUser: false)

        #expect(abs(controller.groupLevel.signed - (1 + 0.5 - 0.3) / 3) < 1e-9)
        let dimmed = Level(dim: 0.4, brightness: 0)
        controller.setGroupLevel(dimmed)
        #expect(displays.allSatisfy { $0.level == dimmed })
        #expect(abs(controller.groupLevel.dim - dimmed.dim) < 1e-9)

        controller.settings.allowDimming = false
        controller.setGroupLevel(dimmed)
        #expect(displays.allSatisfy { $0.level == Level(brightness: 0) })
    }

    @Test @MainActor func finding3PendingAdjustmentIsDroppedWhenSwitchingFromMatchMacToSun() async throws {
        let (controller, displays) = Fixtures.controller([(.builtin, .preview), (.external, .preview)])
        let display = displays[1]
        let auto = try #require(controller.auto)
        auto.learnDelay = .milliseconds(20)
        controller.settings.location = SavedLocation(latitude: 90, longitude: 0, approximate: false)
        controller.settings.autoMode = .sync
        auto.update()

        display.setLevel(Level(brightness: 0.12))
        controller.settings.autoMode = .sun
        auto.update()
        try await Task.sleep(for: .milliseconds(90))

        #expect(display.settings.syncCurve == DisplaySettings().syncCurve)
        #expect(display.settings.sunCurve == DisplaySettings().sunCurve)
        #expect(controller.store[display.uuid].sunCurve == DisplaySettings().sunCurve)
    }

    @Test @MainActor func finding3ReturningToSunDoesNotReviveItsOldPendingAdjustment() async throws {
        let (controller, displays) = Fixtures.controller([(.external, .preview)])
        let auto = try #require(controller.auto)
        auto.learnDelay = .milliseconds(20)
        controller.settings.location = SavedLocation(latitude: 90, longitude: 0, approximate: false)
        controller.settings.autoMode = .sun
        auto.update()
        displays[0].setLevel(Level(brightness: 0.12))

        controller.settings.autoMode = .off
        auto.update()
        controller.settings.autoMode = .sun
        auto.update()
        try await Task.sleep(for: .milliseconds(90))

        #expect(displays[0].settings.sunCurve == DisplaySettings().sunCurve)
    }

    @Test @MainActor func finding3ForgetCancelsPendingLearningAndResetsConnectedAndSavedCurves() async throws {
        let (controller, displays) = Fixtures.controller([(.builtin, .preview), (.external, .preview)])
        let auto = try #require(controller.auto)
        auto.learnDelay = .milliseconds(20)
        controller.settings.location = SavedLocation(latitude: 90, longitude: 0, approximate: false)
        controller.settings.autoMode = .sun
        auto.update()
        let baseline = DisplaySettings()
        var learned = baseline
        learned.syncCurve = Curve(from: 0.1, to: 0.7)
        learned.sunCurve = Curve(from: 0.2, to: 0.8)
        for display in displays { display.settings = learned }
        controller.store["disconnected"] = learned
        displays[1].setLevel(Level(brightness: 0.12))

        auto.forgetAdjustments()
        try await Task.sleep(for: .milliseconds(90))

        for display in displays {
            #expect(display.settings.syncCurve == baseline.syncCurve)
            #expect(display.settings.sunCurve == baseline.sunCurve)
        }
        for key in displays.map(\.uuid) + ["disconnected"] {
            #expect(controller.store[key].syncCurve == baseline.syncCurve)
            #expect(controller.store[key].sunCurve == baseline.sunCurve)
        }
    }

    @Test @MainActor func finding3AStableSunModeStillLearnsAndSavesUserAdjustments() async throws {
        let (controller, displays) = Fixtures.controller([(.external, .preview)])
        let display = displays[0]
        let auto = try #require(controller.auto)
        auto.learnDelay = .milliseconds(20)
        controller.settings.location = SavedLocation(latitude: 90, longitude: 0, approximate: false)
        controller.settings.autoMode = .sun
        auto.update()
        let input = try #require(auto.currentInput)

        display.setLevel(Level(brightness: 0.55))

        #expect(
            await Fixtures.eventually(timeout: 3) {
                abs(controller.store[display.uuid].sunCurve.value(at: input) - 0.55) < 0.01
            })
        #expect(display.settings.sunCurve != DisplaySettings().sunCurve)
        #expect(display.settings.syncCurve == DisplaySettings().syncCurve)
    }

    @Test(arguments: [
        ("Europe/Madrid", 40.40, -3.6833),
        ("America/Lima", -12.05, -77.05),
        ("Asia/Jakarta", -6.1667, 106.80),
    ])
    func finding7KnownZonesUseTheirRepresentativeCoordinates(identifier: String, latitude: Double, longitude: Double)
        throws
    {
        let zone = try #require(TimeZone(identifier: identifier))
        let dates = [
            Date(timeIntervalSince1970: 1_768_478_400),  // 2026-01-15 UTC
            Date(timeIntervalSince1970: 1_784_116_800),  // 2026-07-15 UTC
        ]
        for date in dates {
            let location = AutoBrightness.approximateLocation(timeZone: zone, date: date)
            #expect(location.approximate)
            #expect(abs(location.latitude - latitude) < 0.02)
            #expect(abs(location.longitude - longitude) < 0.02)
        }
    }

    @Test func finding7AnUnknownFixedOffsetWrapsAcrossTheDateLine() throws {
        let zone = try #require(TimeZone(secondsFromGMT: 14 * 3600))
        let location = AutoBrightness.approximateLocation(timeZone: zone, date: Date(timeIntervalSince1970: 0))
        #expect(location.approximate)
        #expect(abs(location.longitude - -150) < 1e-9)
    }

    @Test @MainActor func finding4ChangingTimeZoneRefreshesGuessAndKeepsRealLocation() throws {
        let (controller, _) = Fixtures.controller([])
        let london = try #require(TimeZone(identifier: "Europe/London"))
        let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let original = AutoBrightness.approximateLocation(timeZone: london)
        controller.settings.location = original

        controller.auto.refreshApproximateLocation(timeZone: losAngeles)

        #expect(controller.settings.location == AutoBrightness.approximateLocation(timeZone: losAngeles))
        #expect(controller.settings.location != original)

        let real = SavedLocation(latitude: 51.51, longitude: -0.12, approximate: false)
        controller.settings.location = real
        controller.auto.refreshApproximateLocation(timeZone: losAngeles)
        #expect(controller.settings.location == real)
    }

    @Test(arguments: [true, false])
    @MainActor func finding5ExplicitlyUnsupportedInputIsHiddenButNullInputCanBeWriteOnly(unsupported: Bool) async {
        let transport = FakeTransport(values: [VCP.brightness: (55, 100), VCP.volume: (20, 100)])
        if unsupported { transport.unsupported.insert(VCP.inputSource) }
        let (display, channel) = makeDDCDisplay(transport: transport, id: 0xF003_0001)

        let reportedInput = await channel.read(VCP.inputSource)
        #expect(reportedInput == (unsupported ? .unsupported : .null))
        await display.probe()

        #expect(display.hardwareConfirmed)
        #expect(display.hasVolume)
        #expect(display.offersInput == !unsupported)
    }

    @Test func finding9ParserRejectsMalformedButChecksummedDDCFrames() {
        let malformed = [
            vcpReply(source: 0x60),
            vcpReply(length: 0x08),
            vcpReply(length: 0x87),
            vcpReply(length: 0x89),
            vcpReply(result: 0x02),
            [0x60, 0x80, 0xB0],
        ]
        for bytes in malformed {
            #expect(DDCPacket.parseReply(bytes, vcp: VCP.brightness) == .invalid, "Bytes: \(bytes)")
        }
    }

    @Test func finding9ParserStillAcceptsValidUnsupportedAndPaddedNullReplies() {
        #expect(DDCPacket.parseReply(vcpReply(), vcp: VCP.brightness) == .value(current: 63, maximum: 100))
        #expect(DDCPacket.parseReply(vcpReply(result: 0x01), vcp: VCP.brightness) == .unsupported)
        let paddedNull: [UInt8] = [0x6E, 0x80, 0xBE, 0, 0, 0, 0, 0, 0, 0, 0]
        #expect(DDCPacket.parseReply(paddedNull, vcp: VCP.brightness) == .null)
    }

    @Test func finding9DDCReadRetriesMalformedReplyBeforeAcceptingValue() async {
        let transport = RoundThreeReplyTransport([vcpReply(length: 0x87, current: 5), vcpReply()])
        let channel = DDCChannel(transport: transport, queue: DispatchQueue(label: "luna.tests.round-three.retry"))
        channel.timing = DDCTiming(writeGap: 0, replyDelay: 0, attempts: 2)

        let reply = await channel.read(VCP.brightness)

        #expect(reply == .value(current: 63, maximum: 100))
        #expect(transport.readCount == 2)
    }

    @Test @MainActor func finding6AssigningAShortcutTransfersItAndNilClearsIt() {
        let defaults = Fixtures.defaults()
        let settings = AppSettings(defaults: defaults)
        let brightness = KeyCombo(keyCode: 7, modifiers: 256)
        let corners = KeyCombo(keyCode: 8, modifiers: 256)
        settings.setShortcut(brightness, for: .brightnessUp)
        settings.setShortcut(corners, for: .toggleCorners)
        #expect(settings.shortcuts[.brightnessUp] == brightness)

        settings.setShortcut(brightness, for: .brightnessDown)

        #expect(settings.shortcuts == [.brightnessDown: brightness, .toggleCorners: corners])
        #expect(AppSettings(defaults: defaults).shortcuts == settings.shortcuts)

        settings.setShortcut(nil, for: .brightnessDown)
        #expect(AppSettings(defaults: defaults).shortcuts == [.toggleCorners: corners])
    }

    @Test(arguments: [false, true])
    @MainActor func finding8OnlyAppliedGammaNeedsRestoring(readable: Bool) {
        var valuesWritten: [CGGammaValue] = []
        var restoreCount = 0
        let access = Dimmer.GammaAccess(
            read: { _, _, red, green, blue, count in
                guard readable else { return .failure }
                red?[0] = 1
                green?[0] = 1
                blue?[0] = 1
                count?.pointee = 1
                return .success
            },
            write: { _, _, red, _, _ in
                if let value = red?.pointee { valuesWritten.append(value) }
                return .success
            },
            restore: { restoreCount += 1 })
        let dimmer = Dimmer(gamma: access, gammaDidChange: { _ in })
        let id: CGDirectDisplayID = 0xF003_0002

        dimmer.set(0.4, for: id, method: .gamma)
        dimmer.reset(id)

        #expect(valuesWritten == (readable ? [CGGammaValue(0.4)] : []))
        #expect(restoreCount == (readable ? 1 : 0))
    }

    @Test("Part B #10: Quantized brightness writes coalesce during a glide and still reapply on wake")
    @MainActor func recommendation10DDCGlideSkipsDuplicateWireValuesButWakeReapplies() async throws {
        let transport = FakeTransport(values: [VCP.brightness: (51, 100)])
        let (display, channel) = makeDDCDisplay(transport: transport, id: 0xF003_0003)
        let initial = Level(brightness: 0.506)
        let target = Level(brightness: 0.514)
        display.setLevel(initial, byUser: false)
        _ = await channel.read(VCP.brightness)
        let initialWrites = transport.writes.count
        #expect(initialWrites > 0)

        display.animate(to: target, duration: 0.2)
        try #require(await Fixtures.eventually(timeout: 3) { !display.isAnimating })
        _ = await channel.read(VCP.brightness)

        #expect(abs(display.level.brightness - target.brightness) < 1e-9)
        let glideValues = transport.writes.dropFirst(initialWrites).filter { $0.vcp == VCP.brightness }.map(\.value)
        let byValue = Dictionary(grouping: glideValues, by: { $0 })
        #expect(byValue.count <= 2)
        #expect(byValue.values.allSatisfy { $0.count <= 2 })

        let beforeWake = transport.writes.count
        display.reapply()
        _ = await channel.read(VCP.brightness)
        let reapplied = transport.writes.dropFirst(beforeWake).filter { $0.vcp == VCP.brightness }.map(\.value)
        #expect(reapplied == [51, 51])

        let beforeChange = transport.writes.count
        display.setLevel(Level(brightness: 0.6), byUser: false)
        _ = await channel.read(VCP.brightness)
        let changed = transport.writes.dropFirst(beforeChange).filter { $0.vcp == VCP.brightness }.map(\.value)
        #expect(changed == [60, 60])
    }

    @Test(arguments: [(0.075, 0.25), (0.925, 0.70)])
    func finding10CurveReturnsTheLearnedValueNearEitherEndpoint(input: Double, chosen: Double) {
        var curve = Curve(from: 0, to: 1)
        curve.learn(x: input, y: chosen)

        #expect(abs(curve.value(at: input) - chosen) <= 0.01)
        let sampled = (0...100).map { curve.value(at: Double($0) / 100) }
        #expect(zip(sampled, sampled.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @MainActor private func makeDDCDisplay(transport: FakeTransport, id: CGDirectDisplayID) -> (Display, DDCChannel) {
        let defaults = Fixtures.defaults()
        let display = Display(
            id: id, uuid: "round-three-ddc", name: "Fake monitor", kind: .external, identity: DisplayIdentity(),
            control: .ddc, app: AppSettings(defaults: defaults), store: DisplayStore(defaults: defaults))
        let channel = DDCChannel(transport: transport, queue: DispatchQueue(label: "luna.tests.round-three.monitor"))
        display.ddc = channel
        channel.timing = .instant
        return (display, channel)
    }

    private func vcpReply(source: UInt8 = 0x6E, length: UInt8 = 0x88, result: UInt8 = 0, current: UInt8 = 63) -> [UInt8]
    {
        let body: [UInt8] = [source, length, 0x02, result, VCP.brightness, 0, 0, 100, 0, current]
        return body + [DDCPacket.checksum(body, seed: 0x50)]
    }
}

private final class RoundThreeReplyTransport: DDCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let replies: [[UInt8]]
    private var reads = 0

    init(_ replies: [[UInt8]]) { self.replies = replies }

    var readCount: Int { lock.withLock { reads } }

    func write(_ packet: [UInt8], source: UInt8) -> Bool { true }

    func read(_ request: [UInt8], timing: DDCTiming) -> [UInt8]? {
        lock.withLock {
            defer { reads += 1 }
            return replies.indices.contains(reads) ? replies[reads] : nil
        }
    }
}

@Suite struct DaylightTests {
    @Test func aLowWinterSunStillReachesFullDaylightAtNoon() {
        // 65° N on the winter solstice: the sun clears the horizon by about 1.5° at noon.
        let start = Date(timeIntervalSince1970: 1_797_811_200)  // 2026-12-21 00:00 UTC
        let peak =
            (0..<1440).map {
                Solar.daylight(at: start.addingTimeInterval(Double($0) * 60), latitude: 65, longitude: 0)
            }.max() ?? 0
        #expect(peak > 0.99)
    }

    @Test func polarNightNeverReachesFullDaylight() {
        let start = Date(timeIntervalSince1970: 1_797_811_200)
        let peak =
            (0..<1440).map {
                Solar.daylight(at: start.addingTimeInterval(Double($0) * 60), latitude: 80, longitude: 0)
            }.max() ?? 0
        #expect(peak < 0.5)
    }

    @Test func zoneTableCoordinatesParseWithAndWithoutSeconds() throws {
        let table =
            "# comment\nES\t+4024-00341\tEurope/Madrid\tSpain (mainland)\nUS\t+340308-1181434\tAmerica/Los_Angeles\tPacific\nXX\tgarbage\tBad/Zone\n"
        let cities = TimeZoneCities.parse(table)
        let madrid = try #require(cities["Europe/Madrid"])
        #expect(abs(madrid.latitude - 40.4) < 1e-9)
        #expect(abs(madrid.longitude - -(3 + 41.0 / 60)) < 1e-9)
        let angeles = try #require(cities["America/Los_Angeles"])
        #expect(abs(angeles.latitude - (34 + 3.0 / 60 + 8.0 / 3600)) < 1e-9)
        #expect(abs(angeles.longitude - -(118 + 14.0 / 60 + 34.0 / 3600)) < 1e-9)
        #expect(cities["Bad/Zone"] == nil)
    }
}

/// Luna 0.1.59's shortcut actions, to read settings the way it does.
private enum LegacyShortcutAction: String, Codable {
    case brightnessUp, brightnessDown, toggleXDR, toggleCorners
}
