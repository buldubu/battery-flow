import Foundation
import SwiftUI

enum AppAppearance: String, CaseIterable, Identifiable {
    case system = "System", light = "Light", dark = "Dark"
    var id: Self { self }
    var colorScheme: ColorScheme? { self == .system ? nil : (self == .light ? .light : .dark) }
}
enum MenuBarReadout: String, CaseIterable, Identifiable {
    case iconOnly = "Icon Only"
    case percentage = "Percentage"
    case power = "Power (W)"
    case timeRemaining = "Time Remaining"
    case percentageAndPower = "Percentage & Power"
    var id: Self { self }
}
enum HistoryMetric: String, CaseIterable, Identifiable {
    case power = "Power", charge = "Charge"
    var id: Self { self }
}
enum HistoryRange: String, CaseIterable, Identifiable, Sendable {
    case hour = "1H", day = "24H", week = "7D", month = "30D"
    var id: Self { self }
    var duration: TimeInterval {
        switch self { case .hour: 3600; case .day: 86400; case .week: 7 * 86400; case .month: 30 * 86400 }
    }
}

@MainActor
final class AppPreferences: ObservableObject {
    static let validLowBatteryGuardThresholds = [10, 15, 20, 25]
    static let validLowBatteryAlertThresholds = [10, 15, 20, 25, 30]
    static let validChargeTargetAlertThresholds = [80, 85, 90, 95, 100]
    static let validHighPowerAlertThresholds = [15, 20, 25, 30, 40, 50]

    private let defaults: UserDefaults
    @Published var appearance: AppAppearance { didSet { defaults.set(appearance.rawValue, forKey: "appearance") } }
    @Published var menuBarReadout: MenuBarReadout {
        didSet {
            defaults.set(menuBarReadout.rawValue, forKey: "menuBarReadout")
            defaults.set(showPercentage, forKey: "showPercentage")
        }
    }
    var showPercentage: Bool {
        get { menuBarReadout == .percentage || menuBarReadout == .percentageAndPower }
        set { menuBarReadout = newValue ? .percentage : .iconOnly }
    }
    @Published var awakeMode: AwakeMode { didSet { defaults.set(awakeMode.rawValue, forKey: "awakeMode") } }
    @Published var dimOnLidClose: Bool { didSet { defaults.set(dimOnLidClose, forKey: "dimOnLidClose") } }
    @Published var dimOnlyWhenSleepDisabled: Bool {
        didSet { defaults.set(dimOnlyWhenSleepDisabled, forKey: "dimOnlyWhenSleepDisabled") }
    }
    var brightnessBeforeLidClose: Float? {
        get {
            let value = defaults.float(forKey: "brightnessBeforeLidClose")
            return value > 0 && value <= 1 ? value : nil
        }
        set { defaults.set(newValue, forKey: "brightnessBeforeLidClose") }
    }
    @Published var lowBatteryGuardEnabled: Bool {
        didSet { defaults.set(lowBatteryGuardEnabled, forKey: "lowBatteryGuardEnabled") }
    }
    @Published private(set) var lowBatteryGuardPercent: Int
    @Published var notifyLowBattery: Bool {
        didSet { defaults.set(notifyLowBattery, forKey: "notifyLowBattery") }
    }
    @Published private(set) var notifyLowBatteryPercent: Int
    @Published var notifyChargeTarget: Bool {
        didSet { defaults.set(notifyChargeTarget, forKey: "notifyChargeTarget") }
    }
    @Published private(set) var notifyChargeTargetPercent: Int
    @Published var notifyHighPower: Bool {
        didSet { defaults.set(notifyHighPower, forKey: "notifyHighPower") }
    }
    @Published private(set) var notifyHighPowerWatts: Int
    @Published var notifyThermalWarning: Bool {
        didSet { defaults.set(notifyThermalWarning, forKey: "notifyThermalWarning") }
    }
    @Published var animationsEnabled: Bool { didSet { defaults.set(animationsEnabled, forKey: "animationsEnabled") } }
    @Published var recordingEnabled: Bool { didSet { defaults.set(recordingEnabled, forKey: "recordingEnabled") } }
    @Published private(set) var retentionDays: Int
    @Published var historyMetric: HistoryMetric { didSet { defaults.set(historyMetric.rawValue, forKey: "historyMetric") } }
    @Published var historyRange: HistoryRange { didSet { defaults.set(historyRange.rawValue, forKey: "historyRange") } }
    var availableRanges: [HistoryRange] { HistoryRange.allCases.filter { $0.duration <= Double(retentionDays) * 86400 } }

    var cachedHealth: BatteryHealthSnapshot? {
        get {
            guard let data = defaults.data(forKey: "cachedBatteryHealth") else { return nil }
            return try? JSONDecoder().decode(BatteryHealthSnapshot.self, from: data)
        }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "cachedBatteryHealth") }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appearance = AppAppearance(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .system
        if let savedReadout = defaults.string(forKey: "menuBarReadout"),
           let parsed = MenuBarReadout(rawValue: savedReadout) {
            menuBarReadout = parsed
        } else {
            menuBarReadout = defaults.bool(forKey: "showPercentage") ? .percentage : .iconOnly
        }
        awakeMode = AwakeMode(savedValue: defaults.string(forKey: "awakeMode"))
        dimOnLidClose = defaults.object(forKey: "dimOnLidClose") as? Bool ?? true
        dimOnlyWhenSleepDisabled = defaults.object(forKey: "dimOnlyWhenSleepDisabled") as? Bool ?? false
        lowBatteryGuardEnabled = defaults.object(forKey: "lowBatteryGuardEnabled") as? Bool ?? true
        let guardPercent = defaults.integer(forKey: "lowBatteryGuardPercent")
        lowBatteryGuardPercent = Self.validLowBatteryGuardThresholds.contains(guardPercent) ? guardPercent : 15
        notifyLowBattery = defaults.object(forKey: "notifyLowBattery") as? Bool ?? false
        let lowAlert = defaults.integer(forKey: "notifyLowBatteryPercent")
        notifyLowBatteryPercent = Self.validLowBatteryAlertThresholds.contains(lowAlert) ? lowAlert : 20
        notifyChargeTarget = defaults.object(forKey: "notifyChargeTarget") as? Bool ?? false
        let targetAlert = defaults.integer(forKey: "notifyChargeTargetPercent")
        notifyChargeTargetPercent = Self.validChargeTargetAlertThresholds.contains(targetAlert) ? targetAlert : 80
        notifyHighPower = defaults.object(forKey: "notifyHighPower") as? Bool ?? false
        let powerAlert = defaults.integer(forKey: "notifyHighPowerWatts")
        notifyHighPowerWatts = Self.validHighPowerAlertThresholds.contains(powerAlert) ? powerAlert : 25
        notifyThermalWarning = defaults.object(forKey: "notifyThermalWarning") as? Bool ?? true
        animationsEnabled = defaults.object(forKey: "animationsEnabled") as? Bool ?? true
        recordingEnabled = defaults.object(forKey: "recordingEnabled") as? Bool ?? true
        let days = defaults.integer(forKey: "retentionDays")
        let validatedDays = [1, 7, 30].contains(days) ? days : 30
        retentionDays = validatedDays
        historyMetric = HistoryMetric(rawValue: defaults.string(forKey: "historyMetric") ?? "") ?? .power
        let range = HistoryRange(rawValue: defaults.string(forKey: "historyRange") ?? "") ?? .day
        historyRange = range.duration <= Double(validatedDays) * 86400 ? range : .day
    }

    func setRetentionDays(_ days: Int) {
        guard [1, 7, 30].contains(days) else { return }
        retentionDays = days
        defaults.set(days, forKey: "retentionDays")
        if !availableRanges.contains(historyRange) { historyRange = .day }
    }
    func setLowBatteryGuardPercent(_ percent: Int) {
        guard Self.validLowBatteryGuardThresholds.contains(percent) else { return }
        lowBatteryGuardPercent = percent
        defaults.set(percent, forKey: "lowBatteryGuardPercent")
    }
    func setNotifyLowBatteryPercent(_ percent: Int) {
        guard Self.validLowBatteryAlertThresholds.contains(percent) else { return }
        notifyLowBatteryPercent = percent
        defaults.set(percent, forKey: "notifyLowBatteryPercent")
    }
    func setNotifyChargeTargetPercent(_ percent: Int) {
        guard Self.validChargeTargetAlertThresholds.contains(percent) else { return }
        notifyChargeTargetPercent = percent
        defaults.set(percent, forKey: "notifyChargeTargetPercent")
    }
    func setNotifyHighPowerWatts(_ watts: Int) {
        guard Self.validHighPowerAlertThresholds.contains(watts) else { return }
        notifyHighPowerWatts = watts
        defaults.set(watts, forKey: "notifyHighPowerWatts")
    }
}
