import AppKit
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    let preferences: AppPreferences
    let monitor: PowerMonitor
    let history: HistoryStore
    let loginController: LaunchAtLoginController
    let awakeMenu: AwakeMenu
    let exporter = HistoryExportController()
    let lidPermissions = LidPermissions()
    lazy var settings = SettingsWindowController(model: self)

    init() {
        preferences = AppPreferences()
        history = HistoryStore(preferences: preferences)
        monitor = PowerMonitor(history: history, preferences: preferences)
        loginController = LaunchAtLoginController()
        awakeMenu = AwakeMenu(preferences: preferences)
        AppDelegate.model = self
        monitor.start()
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
