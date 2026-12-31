import Foundation
import Testing
@testable import BatteryFlow

@MainActor
final class FakeLoginService: LoginServicing {
    var status: LoginStatus = .notRegistered
    var available = true
    var failure = false
    var registrations = 0
    var unregistrations = 0
    var settingsOpened = 0
    func register() throws {
        registrations += 1
        if failure { throw HealthReadError.failed("Registration failed") }
        status = .enabled
    }
    func unregister() throws {
        unregistrations += 1
        if failure { throw HealthReadError.failed("Unregistration failed") }
        status = .notRegistered
    }
    func openSettings() { settingsOpened += 1 }
}

struct PreferencesHealthTests {
    @Test @MainActor func focusedDefaultsAndRoundTrip() {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        #expect(pref.value.appearance == .system)
        #expect(!pref.value.showPercentage)
        #expect(pref.value.animationsEnabled)
        #expect(pref.value.recordingEnabled)
        #expect(pref.value.retentionDays == 30)
        #expect(pref.value.historyMetric == .power)
        #expect(pref.value.historyRange == .day)
        pref.value.appearance = .dark
        pref.value.showPercentage = true
        pref.value.animationsEnabled = false
        pref.value.recordingEnabled = false
        pref.value.historyMetric = .charge
        pref.value.historyRange = .week
        pref.value.setRetentionDays(7)
        let restored = AppPreferences(defaults: pref.defaults)
        #expect(restored.appearance == .dark)
        #expect(restored.showPercentage)
        #expect(!restored.animationsEnabled)
        #expect(!restored.recordingEnabled)
        #expect(restored.retentionDays == 7)
        #expect(restored.historyRange == .week)
        #expect(restored.historyMetric == .charge)
    }

    @Test @MainActor func invalidPreferencesAndRangeClamping() {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        pref.defaults.set("invalid", forKey: "appearance")
        pref.defaults.set("Temp", forKey: "historyMetric")
        pref.defaults.set(-1, forKey: "retentionDays")
        let restored = AppPreferences(defaults: pref.defaults)
        #expect(restored.appearance == .system)
        #expect(restored.historyMetric == .power)
        #expect(restored.retentionDays == 30)
        restored.historyRange = .month
        restored.setRetentionDays(1)
        #expect(restored.historyRange == .day)
        #expect(restored.availableRanges == [.hour, .day])
        restored.setRetentionDays(400)
        #expect(restored.retentionDays == 1)
    }

    @Test @MainActor func loginInitializationNeverRegistersOrRestoresDesiredState() {
        let service = FakeLoginService()
        let controller = LaunchAtLoginController(service: service)
        #expect(!controller.isEnabled)
        #expect(service.registrations == 0)
        service.status = .enabled
        controller.refresh()
        #expect(controller.isEnabled)
        service.status = .requiresApproval
        controller.refresh()
        #expect(!controller.isEnabled)
        #expect(controller.statusMessage != nil)
        #expect(service.registrations == 0)
        controller.openSettings()
        #expect(service.settingsOpened == 1)
    }

    @Test @MainActor func loginErrorsSurviveRefreshUntilSuccess() {
        let service = FakeLoginService()
        let controller = LaunchAtLoginController(service: service)
        service.failure = true
        controller.setEnabled(true)
        #expect(controller.errorMessage == "Registration failed")
        controller.refresh()
        #expect(controller.errorMessage != nil)
        #expect(!controller.isEnabled)
        service.failure = false
        controller.setEnabled(true)
        #expect(controller.errorMessage == nil)
        #expect(controller.isEnabled)
        controller.setEnabled(false)
        #expect(!controller.isEnabled)
        #expect(service.unregistrations == 1)
    }

    @Test func capacityParsingUsesMacOSValue() throws {
        for value: Any in ["%71", "71%", 71] {
            let data = try JSONSerialization.data(withJSONObject: [
                "SPPowerDataType": [["_name": "spbattery_information",
                    "sppower_battery_health_info": ["sppower_battery_health_maximum_capacity": value]]]
            ])
            #expect(try SystemProfilerHealthReader.maximumCapacity(from: data) == 71)
        }
        #expect(throws: (any Error).self) { try SystemProfilerHealthReader.maximumCapacity(from: Data("{}".utf8)) }
        #expect(throws: (any Error).self) { try SystemProfilerHealthReader.maximumCapacity(from: Data("broken".utf8)) }
    }

    @Test func serviceConditionComesFromMacOSNotCycleCount() {
        var health = BatteryHealthSnapshot(estimate: "Good", maximumCapacityPercent: 71, cycleCount: 1226)
        #expect(!health.needsService)
        #expect(health.title == "Normal")
        health.condition = "Check Battery"
        #expect(health.needsService)
        #expect(health.title == "Service recommended")
    }

    @Test func boundedHealthCommandTimesOutAndHandlesExitFailure() async {
        let start = Date()
        await #expect(throws: (any Error).self) {
            try await BoundedCommand.run(executable: "/bin/sleep", arguments: ["3"], timeout: 0.2)
        }
        #expect(Date().timeIntervalSince(start) < 2)
        await #expect(throws: (any Error).self) {
            try await BoundedCommand.run(executable: "/usr/bin/false", arguments: [], timeout: 1)
        }
    }

    @Test func boundedCommandHonorsTaskCancellation() async {
        let start = Date()
        let task = Task {
            try await BoundedCommand.run(executable: "/bin/sleep", arguments: ["5"], timeout: 10)
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(Date().timeIntervalSince(start) < 2)
    }

    @Test func boundedCommandCompletesFastConcurrentCommandsWithoutDeadlock() async throws {
        try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<40 {
                group.addTask {
                    let data = try await BoundedCommand.run(
                        executable: "/bin/echo", arguments: ["sample-\(index)"], timeout: 5)
                    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            var outputs = Set<String>()
            for try await output in group { outputs.insert(output) }
            #expect(outputs.count == 40)
            #expect(outputs.contains("sample-0") && outputs.contains("sample-39"))
        }
    }

    @Test func boundedCommandTimesOutEvenIfGrandchildHoldsStdoutOpen() async {
        let start = Date()
        await #expect(throws: BoundedCommandError.timedOut) {
            _ = try await BoundedCommand.run(
                executable: "/bin/sh", arguments: ["-c", "/bin/sleep 2 & exit 0"], timeout: 0.25)
        }
        #expect(Date().timeIntervalSince(start) < 1.5)
    }

    @Test func boundedCommandHandlesPreCancelledAndRapidCancellationWithoutHanging() async {
        let preCancelled = Task {
            try await Task.sleep(for: .milliseconds(5))
            return try await BoundedCommand.run(executable: "/bin/sleep", arguments: ["5"], timeout: 10)
        }
        preCancelled.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await preCancelled.value
        }

        for _ in 0..<15 {
            let task = Task {
                try await BoundedCommand.run(executable: "/bin/sleep", arguments: ["5"], timeout: 10)
            }
            task.cancel()
            await #expect(throws: (any Error).self) {
                _ = try await task.value
            }
        }
    }

    @Test @MainActor func menuBarReadoutMigrationAndSafetyNotificationPreferences() {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        #expect(pref.value.menuBarReadout == .iconOnly)
        #expect(!pref.value.dimOnlyWhenSleepDisabled)
        #expect(pref.value.lowBatteryGuardEnabled)
        #expect(pref.value.lowBatteryGuardPercent == 15)
        #expect(!pref.value.notifyLowBattery)
        #expect(pref.value.notifyLowBatteryPercent == 20)
        #expect(!pref.value.notifyChargeTarget)
        #expect(pref.value.notifyChargeTargetPercent == 80)
        #expect(!pref.value.notifyHighPower)
        #expect(pref.value.notifyHighPowerWatts == 25)
        #expect(pref.value.notifyThermalWarning)

        // Legacy showPercentage=true migrates to .percentage when menuBarReadout is absent.
        pref.defaults.removeObject(forKey: "menuBarReadout")
        pref.defaults.set(true, forKey: "showPercentage")
        let migrated = AppPreferences(defaults: pref.defaults)
        #expect(migrated.menuBarReadout == .percentage)
        #expect(migrated.showPercentage)

        migrated.menuBarReadout = .percentageAndPower
        migrated.dimOnlyWhenSleepDisabled = true
        migrated.lowBatteryGuardEnabled = false
        migrated.setLowBatteryGuardPercent(25)
        migrated.setLowBatteryGuardPercent(99) // rejected
        migrated.notifyLowBattery = true
        migrated.setNotifyLowBatteryPercent(15)
        migrated.notifyChargeTarget = true
        migrated.setNotifyChargeTargetPercent(90)
        migrated.notifyHighPower = true
        migrated.setNotifyHighPowerWatts(30)
        migrated.notifyThermalWarning = false

        let restored = AppPreferences(defaults: pref.defaults)
        #expect(restored.menuBarReadout == .percentageAndPower)
        #expect(restored.showPercentage)
        #expect(restored.dimOnlyWhenSleepDisabled)
        #expect(!restored.lowBatteryGuardEnabled)
        #expect(restored.lowBatteryGuardPercent == 25)
        #expect(restored.notifyLowBattery && restored.notifyLowBatteryPercent == 15)
        #expect(restored.notifyChargeTarget && restored.notifyChargeTargetPercent == 90)
        #expect(restored.notifyHighPower && restored.notifyHighPowerWatts == 30)
        #expect(!restored.notifyThermalWarning)
    }
}
