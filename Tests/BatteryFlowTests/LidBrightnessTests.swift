import Foundation
import Testing
@testable import BatteryFlow

@MainActor
struct LidBrightnessTests {
    @MainActor
    private final class Panel {
        var level: Float? = 0.625
        var writable = true
        var writes: [Float] = []

        var display: DisplayBrightness {
            DisplayBrightness(read: { self.level }, write: { value in
                guard self.writable else { return false }
                self.level = value
                self.writes.append(value)
                return true
            })
        }
    }

    @Test func remembersEachLevelOnceDespiteRepeatedNotifications() {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let panel = Panel()
        let lid = LidBrightness(preferences: pref.value, display: panel.display)
        #expect(lid.enabled)
        lid.apply(closed: false)
        lid.apply(closed: true)
        lid.apply(closed: true)
        lid.apply(closed: nil)
        #expect(panel.writes == [0])
        #expect(pref.value.brightnessBeforeLidClose == 0.625)
        lid.apply(closed: false)
        lid.apply(closed: false)
        panel.level = 1
        lid.apply(closed: true)
        lid.apply(closed: false)
        #expect(panel.writes == [0, 0.625, 0, 1])
        #expect(pref.value.brightnessBeforeLidClose == nil)
    }

    @Test func skipsUnavailableInvalidAndAlreadyDarkPanels() {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let panel = Panel()
        let lid = LidBrightness(preferences: pref.value, display: panel.display)
        for value: Float? in [nil, -1, 1.1, .nan, 0] {
            panel.level = value
            lid.apply(closed: true)
            lid.apply(closed: false)
        }
        #expect(panel.writes.isEmpty)
        #expect(pref.value.brightnessBeforeLidClose == nil)
    }

    @Test func failedDimDoesNotClaimTheDisplayAndFailedRestoreIsRetried() {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let panel = Panel()
        let lid = LidBrightness(preferences: pref.value, display: panel.display)
        panel.writable = false
        #expect(!lid.apply(closed: true))
        panel.writable = true
        lid.apply(closed: false)
        #expect(panel.writes.isEmpty)
        lid.apply(closed: true)
        panel.writable = false
        #expect(!lid.apply(closed: false))
        #expect(pref.value.brightnessBeforeLidClose == 0.625)
        panel.writable = true
        #expect(lid.apply(closed: false))
        #expect(panel.writes == [0, 0.625])
    }

    @Test func disablingOrQuittingRestoresAndDisablingPersists() {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let panel = Panel()
        let lid = LidBrightness(preferences: pref.value, display: panel.display)
        lid.apply(closed: true)
        lid.enabled = false
        #expect(!AppPreferences(defaults: pref.defaults).dimOnLidClose)
        lid.apply(closed: true)
        #expect(panel.writes == [0, 0.625])
        lid.enabled = true
        lid.apply(closed: true)
        lid.stop()
        #expect(panel.writes == [0, 0.625, 0, 0.625])
    }

    @Test(arguments: [Float(0), 0.25])
    func relaunchRecoversOnlyIfStillDark(level: Float) {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let panel = Panel()
        LidBrightness(preferences: pref.value, display: panel.display).apply(closed: true)
        let restarted = LidBrightness(preferences: AppPreferences(defaults: pref.defaults), display: panel.display)
        panel.level = nil
        #expect(!restarted.apply(closed: false))
        panel.level = level
        restarted.apply(closed: false)
        #expect(panel.level == (level == 0 ? 0.625 : level))
        #expect(pref.value.brightnessBeforeLidClose == nil)
    }

    @Test func shouldDimGatesDimmingAndPreservesManualBrightnessOverride() {
        @MainActor final class Gate { var allowed = false }
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let panel = Panel()
        let gate = Gate()
        let lid = LidBrightness(preferences: pref.value, display: panel.display, restoreDelay: .zero, shouldDim: { gate.allowed })
        lid.apply(closed: true)
        #expect(panel.writes.isEmpty)
        #expect(pref.value.brightnessBeforeLidClose == nil)

        gate.allowed = true
        lid.apply(closed: true)
        #expect(panel.writes == [0])
        #expect(pref.value.brightnessBeforeLidClose == 0.625)

        // Manual brightness adjustment made before restore completes is preserved.
        panel.level = 0.35
        lid.apply(closed: false)
        #expect(panel.writes == [0])
        #expect(panel.level == 0.35)
        #expect(pref.value.brightnessBeforeLidClose == nil)

        // Disabling shouldDim while dimmed restores brightness immediately on next check.
        lid.apply(closed: true)
        #expect(panel.writes == [0, 0])
        gate.allowed = false
        lid.apply(closed: true)
        #expect(panel.writes == [0, 0, 0.35])
        #expect(pref.value.brightnessBeforeLidClose == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BATTERYFLOW_LIVE_TEST"] == "1"))
    func canObserveLidAndReadBuiltInDisplay() throws {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let display = try #require(DisplayBrightness.builtIn)
        let level = try #require(display.read())
        #expect((0...1).contains(level))
        let readOnly = DisplayBrightness(read: display.read, write: { _ in false })
        let lid = LidBrightness(preferences: pref.value, display: readOnly)
        #expect(lid.start())
        lid.stop()
    }
}
