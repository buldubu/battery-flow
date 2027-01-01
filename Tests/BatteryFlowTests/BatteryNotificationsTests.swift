import Foundation
import Testing
@testable import BatteryFlow

private actor FakeNotificationDelivery: NotificationDelivering {
    private(set) var alerts: [BatteryAlert] = []
    private(set) var authRequests = 0

    func requestAuthorizationIfNeeded() async { authRequests += 1 }
    func deliver(_ alert: BatteryAlert) async { alerts.append(alert) }
}

@MainActor
struct BatteryNotificationsTests {
    @Test func lowBatteryGuardTriggersOnceWithHysteresisAndReportsOutcome() async {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        pref.value.lowBatteryGuardEnabled = true
        pref.value.setLowBatteryGuardPercent(15)
        @MainActor final class GuardStub {
            var calls = 0
            var nextAction = LowBatteryGuardAction(stoppedSession: true, reenabledSystemSleep: true, systemSleepRemainsDisabled: false)
        }
        let delivery = FakeNotificationDelivery()
        let stub = GuardStub()
        let coordinator = BatteryAlertCoordinator(preferences: pref.value, delivery: delivery) {
            stub.calls += 1
            return stub.nextAction
        }

        // Plugged in at 12% must not trigger the battery-only guard.
        let plugged = PowerSnapshot(state: .charging, chargePercent: 12, externalConnected: true)
        await coordinator.evaluate(snapshot: plugged, thermalLevel: .nominal, lidSleepDisabled: true, isLidClosed: false, now: testDate)
        #expect(stub.calls == 0)

        // Dropping to 15% on battery triggers once.
        let low = PowerSnapshot(state: .onBattery, chargePercent: 15, externalConnected: false)
        await coordinator.evaluate(snapshot: low, thermalLevel: .nominal, lidSleepDisabled: true, isLidClosed: false, now: testDate)
        await coordinator.evaluate(snapshot: low, thermalLevel: .nominal, lidSleepDisabled: true, isLidClosed: false, now: testDate.addingTimeInterval(60))
        #expect(stub.calls == 1)
        let firstAlerts = await delivery.alerts
        #expect(firstAlerts.count == 1)
        #expect(firstAlerts[0].title.contains("15%"))
        #expect(firstAlerts[0].body.contains("re-enabled system sleep"))

        // Rising slightly to 18% stays latched; reaching 20% (15 + 5 hysteresis) re-arms.
        let mid = PowerSnapshot(state: .onBattery, chargePercent: 18, externalConnected: false)
        await coordinator.evaluate(snapshot: mid, thermalLevel: .nominal, lidSleepDisabled: true, isLidClosed: false, now: testDate)
        await coordinator.evaluate(snapshot: low, thermalLevel: .nominal, lidSleepDisabled: true, isLidClosed: false, now: testDate)
        #expect(stub.calls == 1)

        let recovered = PowerSnapshot(state: .onBattery, chargePercent: 20, externalConnected: false)
        await coordinator.evaluate(snapshot: recovered, thermalLevel: .nominal, lidSleepDisabled: true, isLidClosed: false, now: testDate)
        stub.nextAction = LowBatteryGuardAction(stoppedSession: false, reenabledSystemSleep: false, systemSleepRemainsDisabled: true)
        await coordinator.evaluate(snapshot: low, thermalLevel: .nominal, lidSleepDisabled: true, isLidClosed: false, now: testDate)
        #expect(stub.calls == 2)
        let secondAlerts = await delivery.alerts
        #expect(secondAlerts.count == 2)
        #expect(secondAlerts[1].title.contains("Lid Sleep Still Disabled"))
    }

    @Test func chargeTargetAlertOnlyFiresOnUpwardCrossing() async {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        pref.value.notifyChargeTarget = true
        pref.value.setNotifyChargeTargetPercent(80)
        let delivery = FakeNotificationDelivery()
        let coordinator = BatteryAlertCoordinator(preferences: pref.value, delivery: delivery) {
            LowBatteryGuardAction(stoppedSession: false, reenabledSystemSleep: false, systemSleepRemainsDisabled: false)
        }

        // Starting already plugged in at 80% should not spam immediately.
        let alreadyAt80 = PowerSnapshot(state: .paused, chargePercent: 80, externalConnected: true)
        await coordinator.evaluate(snapshot: alreadyAt80, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: testDate)
        #expect(await delivery.alerts.isEmpty)

        // Seeing below target then crossing upward triggers once.
        let below = PowerSnapshot(state: .charging, chargePercent: 72, externalConnected: true)
        await coordinator.evaluate(snapshot: below, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: testDate)
        await coordinator.evaluate(snapshot: alreadyAt80, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: testDate)
        await coordinator.evaluate(snapshot: alreadyAt80, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: testDate.addingTimeInterval(60))
        let alerts = await delivery.alerts
        #expect(alerts.count == 1)
        #expect(alerts[0].title == "Battery Reached 80%")
    }

    @Test func sustainedHighPowerAlertRespectsDurationAndCooldown() async {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        pref.value.notifyHighPower = true
        pref.value.setNotifyHighPowerWatts(25)
        let delivery = FakeNotificationDelivery()
        let coordinator = BatteryAlertCoordinator(preferences: pref.value, delivery: delivery) {
            LowBatteryGuardAction(stoppedSession: false, reenabledSystemSleep: false, systemSleepRemainsDisabled: false)
        }

        let high = PowerSnapshot(state: .onBattery, chargePercent: 60, externalConnected: false,
                                 adapter: PowerReading(0), battery: PowerReading(-32), system: PowerReading(32), quality: .valid)
        let normal = PowerSnapshot(state: .onBattery, chargePercent: 60, externalConnected: false,
                                   adapter: PowerReading(0), battery: PowerReading(-10), system: PowerReading(10), quality: .valid)

        // A short spike below 5 minutes resets when power drops.
        await coordinator.evaluate(snapshot: high, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: testDate)
        await coordinator.evaluate(snapshot: high, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: testDate.addingTimeInterval(240))
        await coordinator.evaluate(snapshot: normal, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: testDate.addingTimeInterval(260))
        #expect(await delivery.alerts.isEmpty)

        // Sustained 5 minutes fires once, then cools down for 30 minutes.
        let start = testDate.addingTimeInterval(300)
        await coordinator.evaluate(snapshot: high, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: start)
        await coordinator.evaluate(snapshot: high, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: start.addingTimeInterval(300))
        #expect(await delivery.alerts.count == 1)
        await coordinator.evaluate(snapshot: high, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: start.addingTimeInterval(900))
        #expect(await delivery.alerts.count == 1)
        await coordinator.evaluate(snapshot: high, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: start.addingTimeInterval(2100))
        #expect(await delivery.alerts.count == 2)
    }

    @Test func thermalAlertFiresForClosedLidSeriousAndAnyCriticalHeat() async {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        pref.value.notifyThermalWarning = true
        let delivery = FakeNotificationDelivery()
        let coordinator = BatteryAlertCoordinator(preferences: pref.value, delivery: delivery) {
            LowBatteryGuardAction(stoppedSession: false, reenabledSystemSleep: false, systemSleepRemainsDisabled: false)
        }

        let snap = PowerSnapshot(state: .paused, chargePercent: 80, externalConnected: true)
        // Serious with lid open does not notify; serious with lid closed + lid sleep disabled does.
        await coordinator.evaluate(snapshot: snap, thermalLevel: .serious, lidSleepDisabled: false, isLidClosed: false, now: testDate)
        #expect(await delivery.alerts.isEmpty)

        await coordinator.evaluate(snapshot: snap, thermalLevel: .serious, lidSleepDisabled: true, isLidClosed: true, now: testDate)
        #expect(await delivery.alerts.count == 1)
        // Repeating same level deduplicates.
        await coordinator.evaluate(snapshot: snap, thermalLevel: .serious, lidSleepDisabled: true, isLidClosed: true, now: testDate)
        #expect(await delivery.alerts.count == 1)
        // Escalating to critical notifies again.
        await coordinator.evaluate(snapshot: snap, thermalLevel: .critical, lidSleepDisabled: true, isLidClosed: true, now: testDate)
        #expect(await delivery.alerts.count == 2)
    }

    @Test func lowBatteryGuardAutoRestoresWhenPluggedInAboveThreshold() async {
        @MainActor final class GuardHarness {
            var guardCalls = 0
            var restoreCalls = 0
            var guardAction = LowBatteryGuardAction(stoppedSession: true, reenabledSystemSleep: true, systemSleepRemainsDisabled: false)
            var restoreAction = LowBatteryRestoreAction(restoredSession: true, restoredSystemSleep: true, systemSleepRestoreFailed: false)
        }
        let pref = TestPreferences()
        defer { pref.cleanup() }
        pref.value.lowBatteryGuardEnabled = true
        pref.value.setLowBatteryGuardPercent(15)
        let delivery = FakeNotificationDelivery()
        let harness = GuardHarness()
        let coordinator = BatteryAlertCoordinator(
            preferences: pref.value,
            delivery: delivery,
            enforceLowBatteryGuard: {
                harness.guardCalls += 1
                return harness.guardAction
            },
            restoreLowBatteryGuard: { _ in
                harness.restoreCalls += 1
                return harness.restoreAction
            }
        )

        // 1. Trigger guard on battery at 15%.
        let lowBattery = PowerSnapshot(state: .onBattery, chargePercent: 15, externalConnected: false)
        await coordinator.evaluate(snapshot: lowBattery, thermalLevel: .nominal, lidSleepDisabled: true, isLidClosed: false, now: testDate)
        #expect(harness.guardCalls == 1 && harness.restoreCalls == 0)

        // 2. Plug in while still at or below 15%: must wait until strictly above 15%.
        let pluggedAt14 = PowerSnapshot(state: .charging, chargePercent: 14, externalConnected: true)
        let pluggedAt15 = PowerSnapshot(state: .charging, chargePercent: 15, externalConnected: true)
        await coordinator.evaluate(snapshot: pluggedAt14, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: testDate)
        await coordinator.evaluate(snapshot: pluggedAt15, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: testDate)
        #expect(harness.restoreCalls == 0)

        // 3. Climbing to 16% on charger restores once and notifies.
        let pluggedAt16 = PowerSnapshot(state: .charging, chargePercent: 16, externalConnected: true)
        await coordinator.evaluate(snapshot: pluggedAt16, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: testDate)
        await coordinator.evaluate(snapshot: pluggedAt16, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: testDate.addingTimeInterval(60))
        #expect(harness.restoreCalls == 1)
        let alerts = await delivery.alerts
        #expect(alerts.count == 2)
        #expect(alerts[1].title == "Keep Awake Restored at 16%")
        #expect(alerts[1].body.contains("closed-lid sleep override"))

        // 4. If guard took no restorable action, plugging in above threshold must not restore anything.
        harness.guardAction = LowBatteryGuardAction(stoppedSession: false, reenabledSystemSleep: false, systemSleepRemainsDisabled: false)
        await coordinator.evaluate(snapshot: lowBattery, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: testDate)
        await coordinator.evaluate(snapshot: pluggedAt16, thermalLevel: .nominal, lidSleepDisabled: false, isLidClosed: false, now: testDate)
        #expect(harness.guardCalls == 2 && harness.restoreCalls == 1)
    }
}
