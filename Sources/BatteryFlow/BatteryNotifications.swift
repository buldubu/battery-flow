import Foundation
import UserNotifications

struct BatteryAlert: Equatable, Sendable {
    let identifier: String
    let title: String
    let body: String
}

protocol NotificationDelivering: Sendable {
    func requestAuthorizationIfNeeded() async
    func deliver(_ alert: BatteryAlert) async
}

final class SystemNotificationDelivery: NotificationDelivering, @unchecked Sendable {
    static var isAvailable: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    func requestAuthorizationIfNeeded() async {
        guard Self.isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    func deliver(_ alert: BatteryAlert) async {
        guard Self.isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            guard granted else { return }
        } else if settings.authorizationStatus != .authorized && settings.authorizationStatus != .provisional {
            return
        }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.sound = .default
        let request = UNNotificationRequest(identifier: alert.identifier, content: content, trigger: nil)
        try? await center.add(request)
    }
}

@MainActor
final class BatteryAlertCoordinator {
    static let hysteresisMargin = 5
    static let highPowerSustainedSeconds: TimeInterval = 300
    static let highPowerCooldownSeconds: TimeInterval = 1800

    private let preferences: AppPreferences
    private let delivery: any NotificationDelivering
    private let enforceLowBatteryGuard: @MainActor () async -> LowBatteryGuardAction

    private var lowBatteryGuardTriggered = false
    private var lowBatteryAlertSent = false
    private var sawBelowChargeTarget = false
    private var chargeTargetAlertSent = false
    private var highPowerSince: Date?
    private var lastHighPowerAlertAt: Date?
    private var lastThermalAlertLevel: ThermalLevel = .nominal

    init(preferences: AppPreferences,
         delivery: any NotificationDelivering = SystemNotificationDelivery(),
         enforceLowBatteryGuard: @escaping @MainActor () async -> LowBatteryGuardAction) {
        self.preferences = preferences
        self.delivery = delivery
        self.enforceLowBatteryGuard = enforceLowBatteryGuard
    }

    func requestAuthorizationIfNeeded() async {
        await delivery.requestAuthorizationIfNeeded()
    }

    func evaluate(snapshot: PowerSnapshot, thermalLevel: ThermalLevel,
                  lidSleepDisabled: Bool, isLidClosed: Bool?, now: Date) async {
        await evaluateThermal(thermalLevel: thermalLevel, lidSleepDisabled: lidSleepDisabled, isLidClosed: isLidClosed)
        guard !snapshot.isStale else { return }
        await evaluateLowBatteryGuard(snapshot: snapshot)
        await evaluateLowBatteryAlert(snapshot: snapshot)
        await evaluateChargeTargetAlert(snapshot: snapshot)
        await evaluateHighPowerAlert(snapshot: snapshot, now: now)
    }

    private func evaluateThermal(thermalLevel: ThermalLevel, lidSleepDisabled: Bool, isLidClosed: Bool?) async {
        guard thermalLevel.isElevated else {
            lastThermalAlertLevel = .nominal
            return
        }
        guard preferences.notifyThermalWarning else { return }
        let shouldAlert = thermalLevel == .critical || (thermalLevel == .serious && lidSleepDisabled && isLidClosed == true)
        guard shouldAlert, thermalLevel > lastThermalAlertLevel else { return }
        lastThermalAlertLevel = thermalLevel
        let body: String
        if lidSleepDisabled && isLidClosed == true {
            body = "The Mac is under \(thermalLevel.title.lowercased()) with the lid closed and sleep disabled. Open the lid or allow sleep."
        } else {
            body = thermalLevel.detail
        }
        await delivery.deliver(BatteryAlert(identifier: "batteryflow.thermal", title: thermalLevel.title, body: body))
    }

    private func evaluateLowBatteryGuard(snapshot: PowerSnapshot) async {
        guard preferences.lowBatteryGuardEnabled else {
            lowBatteryGuardTriggered = false
            return
        }
        if snapshot.externalConnected == true {
            lowBatteryGuardTriggered = false
            return
        }
        guard snapshot.externalConnected == false, let percent = snapshot.chargePercent else { return }
        let threshold = preferences.lowBatteryGuardPercent
        if percent >= threshold + Self.hysteresisMargin {
            lowBatteryGuardTriggered = false
            return
        }
        guard percent <= threshold, !lowBatteryGuardTriggered else { return }
        lowBatteryGuardTriggered = true
        let action = await enforceLowBatteryGuard()
        guard action.tookAction else { return }
        let title: String
        let body: String
        if action.reenabledSystemSleep && action.stoppedSession {
            title = "Keep Awake Stopped at \(percent)%"
            body = "Stopped Keep Awake and re-enabled system sleep to protect battery life."
        } else if action.reenabledSystemSleep {
            title = "System Sleep Re-enabled at \(percent)%"
            body = "Re-enabled lid sleep automatically because battery charge dropped to \(percent)%."
        } else if action.systemSleepRemainsDisabled {
            title = "Low Battery (\(percent)%) — Lid Sleep Still Disabled"
            body = action.stoppedSession
                ? "Stopped Keep Awake, but Keep Awake with Lid Closed is still enabled. Turn it off or enable Passwordless Lid Control."
                : "Keep Awake with Lid Closed is still enabled. Turn it off before putting your Mac away."
        } else {
            title = "Keep Awake Stopped at \(percent)%"
            body = "Stopped Keep Awake automatically to conserve battery."
        }
        await delivery.deliver(BatteryAlert(identifier: "batteryflow.guard.lowbattery", title: title, body: body))
    }

    private func evaluateLowBatteryAlert(snapshot: PowerSnapshot) async {
        guard preferences.notifyLowBattery else {
            lowBatteryAlertSent = false
            return
        }
        if snapshot.externalConnected == true {
            lowBatteryAlertSent = false
            return
        }
        guard snapshot.externalConnected == false, let percent = snapshot.chargePercent else { return }
        let threshold = preferences.notifyLowBatteryPercent
        if percent >= threshold + Self.hysteresisMargin {
            lowBatteryAlertSent = false
            return
        }
        guard percent <= threshold, !lowBatteryAlertSent else { return }
        lowBatteryAlertSent = true
        await delivery.deliver(BatteryAlert(
            identifier: "batteryflow.alert.lowbattery",
            title: "Battery at \(percent)%",
            body: "Charge dropped to your \(threshold)% alert threshold."
        ))
    }

    private func evaluateChargeTargetAlert(snapshot: PowerSnapshot) async {
        guard preferences.notifyChargeTarget else {
            chargeTargetAlertSent = false
            sawBelowChargeTarget = false
            return
        }
        guard let percent = snapshot.chargePercent else { return }
        let target = preferences.notifyChargeTargetPercent
        if snapshot.externalConnected == false {
            chargeTargetAlertSent = false
            if percent < target { sawBelowChargeTarget = true }
            return
        }
        guard snapshot.externalConnected == true else { return }
        if percent < target {
            sawBelowChargeTarget = true
            if percent <= target - Self.hysteresisMargin {
                chargeTargetAlertSent = false
            }
            return
        }
        guard sawBelowChargeTarget, !chargeTargetAlertSent else { return }
        chargeTargetAlertSent = true
        await delivery.deliver(BatteryAlert(
            identifier: "batteryflow.alert.chargetarget",
            title: "Battery Reached \(percent)%",
            body: "Charge reached your \(target)% target."
        ))
    }

    private func evaluateHighPowerAlert(snapshot: PowerSnapshot, now: Date) async {
        guard preferences.notifyHighPower, !snapshot.isAwaitingPowerData,
              snapshot.quality != .inconsistent, let watts = snapshot.systemPowerWatts else {
            highPowerSince = nil
            return
        }
        let threshold = Double(preferences.notifyHighPowerWatts)
        guard watts >= threshold else {
            highPowerSince = nil
            return
        }
        if highPowerSince == nil {
            highPowerSince = now
            return
        }
        guard let since = highPowerSince, now.timeIntervalSince(since) >= Self.highPowerSustainedSeconds else { return }
        if let last = lastHighPowerAlertAt, now.timeIntervalSince(last) < Self.highPowerCooldownSeconds { return }
        lastHighPowerAlertAt = now
        await delivery.deliver(BatteryAlert(
            identifier: "batteryflow.alert.highpower",
            title: "High Power Draw (\(ReadingFormat.watts(watts)))",
            body: "Mac power consumption has stayed above \(preferences.notifyHighPowerWatts) W for 5 minutes."
        ))
    }
}
