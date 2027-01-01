import AppKit
import Combine
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    let preferences: AppPreferences
    let monitor: PowerMonitor
    let history: HistoryStore
    let loginController: LaunchAtLoginController
    let awakeMenu: AwakeMenu
    let alerts: BatteryAlertCoordinator
    let exporter = HistoryExportController()
    let lidPermissions = LidPermissions()
    lazy var settings = SettingsWindowController(model: self)
    private var subscriptions = Set<AnyCancellable>()

    init() {
        preferences = AppPreferences()
        history = HistoryStore(preferences: preferences)
        monitor = PowerMonitor(history: history, preferences: preferences)
        loginController = LaunchAtLoginController()
        let awake = AwakeMenu(preferences: preferences)
        awakeMenu = awake
        alerts = BatteryAlertCoordinator(
            preferences: preferences,
            enforceLowBatteryGuard: { [weak awake] in
                await awake?.enforceLowBatteryGuard()
                    ?? LowBatteryGuardAction(stoppedSession: false, reenabledSystemSleep: false, systemSleepRemainsDisabled: false)
            },
            restoreLowBatteryGuard: { [weak awake] now in
                await awake?.restoreAfterLowBatteryGuard(now: now)
                    ?? LowBatteryRestoreAction(restoredSession: false, restoredSystemSleep: false, systemSleepRestoreFailed: false)
            }
        )
        AppDelegate.model = self

        monitor.$snapshot.dropFirst().sink { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.alerts.evaluate(
                    snapshot: snapshot,
                    thermalLevel: self.monitor.thermalLevel,
                    lidSleepDisabled: self.awakeMenu.lidSleepDisabled,
                    isLidClosed: self.awakeMenu.isLidClosed,
                    now: snapshot.timestamp ?? Date()
                )
            }
        }.store(in: &subscriptions)

        monitor.$thermalLevel.sink { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.awakeMenu.thermalLevel = level
                await self.alerts.evaluate(
                    snapshot: self.monitor.snapshot,
                    thermalLevel: level,
                    lidSleepDisabled: self.awakeMenu.lidSleepDisabled,
                    isLidClosed: self.awakeMenu.isLidClosed,
                    now: Date()
                )
            }
        }.store(in: &subscriptions)

        monitor.start()
    }

    func setKeepDisplayOn(_ enabled: Bool) {
        awakeMenu.setKeepDisplayOn(enabled)
    }

    func requestNotificationAccess() {
        Task { await alerts.requestAuthorizationIfNeeded() }
    }
}

@main
struct BatteryFlowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    var body: some Scene {
        MenuBarExtra {
            PowerFlowView(monitor: model.monitor, preferences: model.preferences, history: model.history,
                          exporter: model.exporter, openSettings: { model.settings.show() })
        } label: {
            BatteryMenuLabel(monitor: model.monitor, preferences: model.preferences)
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.settings.show() }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var model: AppModel?
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Self.model?.settings.show()
        return true
    }
    func applicationWillTerminate(_ notification: Notification) {
        Self.model?.awakeMenu.stop()
        Self.model?.monitor.stop()
    }
}
