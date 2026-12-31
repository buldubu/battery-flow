import Foundation
import Testing
@testable import BatteryFlow

actor MockTelemetryReader: TelemetryReading {
    var shouldFail = false
    var inFlight = 0
    var maximumInFlight = 0
    var reads = 0
    var delay: TimeInterval = 0
    var value = telemetry()
    func setReading(_ reading: RawPowerTelemetry) { value = reading }
    func fail() { shouldFail = true }
    func setDelay(_ value: TimeInterval) { delay = value }
    func read() async throws -> RawPowerTelemetry {
        inFlight += 1
        maximumInFlight = max(maximumInFlight, inFlight)
        reads += 1
        defer { inFlight -= 1 }
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        if shouldFail { throw HealthReadError.failed("Telemetry failed") }
        return value
    }
}

actor MockHealthReader: HealthReading {
    var shouldFail = false
    var reads = 0
    func fail() { shouldFail = true }
    func readHealth() throws -> ProfiledBatteryHealth {
        reads += 1
        if shouldFail { throw HealthReadError.failed("Health failed") }
        return ProfiledBatteryHealth(maximumCapacityPercent: 71, condition: "Check Battery", cycleCount: 1226)
    }
}

@MainActor
func awaitHealth(_ monitor: PowerMonitor) async {
    for _ in 0..<1000 {
        if !monitor.isRefreshingHealth { return }
        await Task.yield()
    }
    Issue.record("Health refresh did not complete")
}

struct MonitorTests {
    @Test @MainActor func pollingIntervals() {
        #expect(PowerMonitor.interval(panelVisible: true, lowPowerMode: false) == 1)
        #expect(PowerMonitor.interval(panelVisible: false, lowPowerMode: false) == 30)
        #expect(PowerMonitor.interval(panelVisible: true, lowPowerMode: true) == 2)
        #expect(PowerMonitor.interval(panelVisible: false, lowPowerMode: true) == 60)
    }

    @Test @MainActor func telemetryFailureKeepsLastSuccessfulTimestamp() async {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let history = HistoryStore(preferences: pref.value, files: MemoryHistoryFiles(), clock: FixedClock())
        let reader = MockTelemetryReader()
        let monitor = PowerMonitor(history: history, reader: reader, healthReader: MockHealthReader(), clock: FixedClock())
        await monitor.refresh()
        #expect(monitor.snapshot.timestamp == testDate)
        #expect(history.points.count == 1)
        await reader.fail()
        await monitor.refresh()
        #expect(monitor.snapshot.timestamp == testDate)
        #expect(monitor.snapshot.isStale)
        #expect(monitor.snapshot.adapter.watts == nil)
        #expect(history.points.count == 1)
        #expect(monitor.health.needsService)
    }

    @Test @MainActor func healthRefreshIsCachedAndFailureRetainsDatedCapacity() async {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let healthReader = MockHealthReader()
        let history = HistoryStore(preferences: pref.value, files: MemoryHistoryFiles(), clock: FixedClock())
        let monitor = PowerMonitor(history: history, reader: MockTelemetryReader(), healthReader: healthReader, clock: FixedClock())
        monitor.refreshHealth()
        await awaitHealth(monitor)
        #expect(monitor.health.maximumCapacityPercent == 71)
        #expect(monitor.health.capacityUpdatedAt == testDate)
        monitor.refreshHealth()
        #expect(await healthReader.reads == 1)
        await healthReader.fail()
        monitor.refreshHealth(force: true)
        await awaitHealth(monitor)
        #expect(monitor.health.maximumCapacityPercent == 71)
        #expect(monitor.health.capacityUpdatedAt == testDate)
        #expect(monitor.health.errorMessage == "Health failed")
        #expect(await healthReader.reads == 2)
    }

    @Test @MainActor func refreshRequestsNeverOverlap() async {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let history = HistoryStore(preferences: pref.value, files: MemoryHistoryFiles(), clock: FixedClock())
        let reader = MockTelemetryReader()
        await reader.setDelay(0.02)
        let monitor = PowerMonitor(history: history, reader: reader, healthReader: MockHealthReader(), clock: FixedClock())
        async let first: Void = monitor.refresh()
        async let second: Void = monitor.refresh()
        async let third: Void = monitor.refresh()
        _ = await (first, second, third)
        #expect(await reader.maximumInFlight == 1)
        #expect(history.points.count == 1)
    }

    @Test @MainActor func sleepStopsReadsAndWakeResetsStaleState() async {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let history = HistoryStore(preferences: pref.value, files: MemoryHistoryFiles(), clock: FixedClock())
        let reader = MockTelemetryReader()
        let monitor = PowerMonitor(history: history, reader: reader, healthReader: MockHealthReader(), clock: FixedClock())
        await monitor.refresh()
        monitor.setSleeping(true)
        await monitor.refresh()
        #expect(await reader.reads == 1)
        #expect(monitor.snapshot.isStale)
        monitor.setSleeping(false)
        await monitor.refresh()
        #expect(await reader.reads == 2)
        #expect(!monitor.snapshot.isStale)
    }

    @Test @MainActor func shortSleepResetsPresentationSmoothingAndCachedPower() async {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let clock = MutableClock()
        let history = HistoryStore(preferences: pref.value, files: MemoryHistoryFiles(), clock: clock)
        let reader = MockTelemetryReader()
        var raw = telemetry()
        raw.externalConnected = false
        raw.directAdapterPowerMilliwatts = 0
        raw.directBatteryPowerMilliwatts = -20000
        raw.directSystemLoadMilliwatts = 20000
        raw.powerSampleCounter = 1
        raw.batteryPowerSampleCounter = 1
        raw.systemLoadSampleCounter = 1
        await reader.setReading(raw)
        let monitor = PowerMonitor(history: history, reader: reader, healthReader: MockHealthReader(), clock: clock)
        await monitor.refresh()
        #expect(monitor.snapshot.system.watts == 20)

        monitor.setSleeping(true)
        clock.advance(20)
        monitor.setSleeping(false)
        // Before counters advance, pre-sleep wattages must not leak into post-wake presentation.
        await monitor.refresh()
        #expect(monitor.snapshot.isAwaitingPowerData)
        #expect(monitor.snapshot.system.watts == nil)

        // When fresh telemetry arrives after wake, smoothing must reset instead of blending pre-sleep 20 W.
        raw.directBatteryPowerMilliwatts = -6000
        raw.directSystemLoadMilliwatts = 6000
        raw.batteryPowerSampleCounter = 2
        raw.systemLoadSampleCounter = 2
        await reader.setReading(raw)
        clock.advance(1)
        await monitor.refresh()
        #expect(monitor.snapshot.system.watts == 6)
    }

    @Test @MainActor func backwardClockStepAllowsHealthRefresh() async {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let clock = MutableClock()
        let healthReader = MockHealthReader()
        let history = HistoryStore(preferences: pref.value, files: MemoryHistoryFiles(), clock: clock)
        let monitor = PowerMonitor(history: history, reader: MockTelemetryReader(), healthReader: healthReader, clock: clock)
        monitor.refreshHealth()
        await awaitHealth(monitor)
        #expect(await healthReader.reads == 1)
        clock.advance(-120)
        monitor.refreshHealth()
        await awaitHealth(monitor)
        #expect(await healthReader.reads == 2)
    }

    @Test @MainActor func lowPowerHiddenPollingCatchesUpInsteadOfCreatingTwoMinuteGap() async {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let clock = ManualPollingClock()
        let history = HistoryStore(preferences: pref.value, files: MemoryHistoryFiles(), clock: clock)
        let reader = MockTelemetryReader()
        let monitor = PowerMonitor(history: history, reader: reader, healthReader: MockHealthReader(), clock: clock)
        monitor.setLowPowerMode(true)
        monitor.start(observeSystem: false)
        defer { monitor.stop() }
        for _ in 0..<100 where clock.intervals.isEmpty { await Task.yield() }
        #expect(history.points.count == 1)
        #expect(clock.intervals == [60])

        // Simulate a poll waking 0.2 seconds early relative to the 60-second recording threshold.
        clock.advance(59.8)
        await monitor.refresh()
        #expect(history.points.count == 1)
        #expect(history.secondsUntilNextRecord(at: clock.now) != nil)
        let remaining = history.secondsUntilNextRecord(at: clock.now) ?? 99
        #expect(remaining > 0 && remaining < 0.5)

        // Advancing past the 60s mark records cleanly without a 120s gap.
        clock.advance(0.4)
        await monitor.refresh()
        #expect(history.points.count == 2)
        let gap = history.points[1].timestamp.timeIntervalSince(history.points[0].timestamp)
        #expect(gap >= 60 && gap < 62)
    }

    @Test @MainActor func thermalLevelOrdersSeverityAndUpdatesMonitor() {
        #expect(ThermalLevel.nominal < .fair && ThermalLevel.fair < .serious && ThermalLevel.serious < .critical)
        #expect(!ThermalLevel.nominal.isElevated && !ThermalLevel.fair.isElevated)
        #expect(ThermalLevel.serious.isElevated && ThermalLevel.critical.isElevated)
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let history = HistoryStore(preferences: pref.value, files: MemoryHistoryFiles(), clock: FixedClock())
        let monitor = PowerMonitor(history: history, reader: MockTelemetryReader(), healthReader: MockHealthReader(), clock: FixedClock())
        #expect(monitor.thermalLevel == .nominal)
        monitor.setThermalLevel(.serious)
        #expect(monitor.thermalLevel == .serious)
        monitor.setThermalLevel(.critical)
        #expect(monitor.thermalLevel == .critical)
    }
}

struct LiveIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BATTERYFLOW_LIVE_TEST"] == "1"))
    func currentMacTelemetryAndHealth() async throws {
        let raw = try await BatteryTelemetryReader().read()
        let snapshot = PowerMath.snapshot(from: raw)
        #expect(snapshot.chargePercent != nil)
        #expect(snapshot.state != .unavailable)
        #expect(snapshot.quality != .inconsistent)
        let report = try await SystemProfilerHealthReader().readHealth()
        print("LIVE: charge=\(snapshot.chargeText), state=\(snapshot.state.title), quality=\(snapshot.quality), health=\(report.condition ?? raw.healthEstimate ?? "Unavailable"), maximumCapacity=\(report.maximumCapacityPercent.map(String.init) ?? "Unavailable")%")
    }
}
