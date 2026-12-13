import AppKit

@MainActor
final class AwakeMenu: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let session: AwakeSession
    private let systemSleep = SystemSleep()
    private var showingMenu = false
    private var changingSleep = false

    init(preferences: AppPreferences) {
        session = AwakeSession(preferences: preferences)
        super.init()
        item.autosaveName = "BatteryFlowKeepAwake"
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        session.onUnexpectedExit = { [weak self] in
            self?.updateIcon()
            self?.showError("Keep Awake ended unexpectedly.")
        }
        updateIcon()
        if CommandLine.arguments.contains("--keep-awake") { toggleSession() }
    }

    func stop() { session.stop() }

    private func updateIcon() {
        guard let button = item.button else { return }
        let active = session.isActive
        let label = "Battery Flow Keep Awake, \(active ? "on" : "off")"
        let help = "Click to turn Keep Awake \(active ? "off" : "on"). Right-click for options."
        button.image = NSImage(systemSymbolName: active ? "cup.and.saucer.fill" : "cup.and.saucer",
                               accessibilityDescription: label)
        button.image?.isTemplate = true
        button.toolTip = "\(label)\n\(help)"
        button.setAccessibilityLabel(label)
        button.setAccessibilityHelp(help)
    }

    @objc private func clicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showMenu()
        } else {
            toggleSession()
        }
    }

    @objc private func toggleSession() {
        do { try session.toggle() }
        catch { showError("Could not start Keep Awake. \(error.localizedDescription)") }
        updateIcon()
    }

    @objc private func toggleDisplay() {
        do { try session.select(session.mode == .display ? .idle : .display) }
        catch { showError("Could not change the display setting. \(error.localizedDescription)") }
        updateIcon()
    }

    private func showMenu() {
        guard !showingMenu, let button = item.button else { return }
        showingMenu = true
        button.highlight(true)
        Task {
            defer {
                button.highlight(false)
                showingMenu = false
            }
            async let disabled = systemSleep.disabled()
            async let external = SleepRequest.current(excluding: session.pid)
            let menu = await makeMenu(disabled: disabled, external: external)
            let y = button.isFlipped ? button.bounds.maxY + 4 : button.bounds.minY - 4
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: button)
        }
    }

    private func makeMenu(disabled: Bool?, external: [SleepRequest]?) -> NSMenu {
        let menu = NSMenu(title: "Keep Awake")
        menu.autoenablesItems = false
        @discardableResult
        func add(_ title: String, symbol: String, action: Selector? = nil) -> NSMenuItem {
            let row = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            row.target = self
            row.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            row.isEnabled = action != nil
            return row
        }

        add("Keep Mac Awake", symbol: "cup.and.saucer", action: #selector(toggleSession))
            .state = session.isActive ? .on : .off
        let display = add("Keep Display On", symbol: "display", action: #selector(toggleDisplay))
        display.state = session.mode == .display ? .on : .off
        display.toolTip = "Keep the display on while Keep Awake is active."
        menu.addItem(.separator())
        if changingSleep {
            add("Updating Sleep Settings…", symbol: "clock")
        } else if let disabled {
            let row = add("Keep Awake with Lid Closed", symbol: "laptopcomputer", action: #selector(changeSleep(_:)))
            row.state = disabled ? .on : .off
            row.representedObject = !disabled
            let note = "System-wide, even after quitting"
            if #available(macOS 14.4, *) { row.subtitle = note }
            else { row.toolTip = note }
        } else {
            add("Sleep Settings Unavailable", symbol: "exclamationmark.circle")
        }
        if let external, !external.isEmpty {
            let row = add("Apps Preventing Sleep", symbol: "square.stack.3d.up")
            row.submenu = requestsMenu(external)
            row.isEnabled = true
        } else if external == nil {
            add("Other Apps Unavailable", symbol: "square.stack.3d.up")
        }
        return menu
    }

    private func requestsMenu(_ requests: [SleepRequest]) -> NSMenu {
        let menu = NSMenu(title: "Apps Preventing Sleep")
        let rows = requests.map { request -> NSMenuItem in
            let app = request.application
            let name = app?.localizedName ?? request.fallbackName
            let row = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            if #available(macOS 14.4, *) { row.subtitle = request.scope.rawValue }
            else { row.title += " · " + request.scope.rawValue }
            if let icon = app?.icon?.copy() as? NSImage {
                icon.size = NSSize(width: 18, height: 18)
                row.image = icon
            } else {
                row.image = NSImage(systemSymbolName: "cup.and.saucer", accessibilityDescription: nil)
            }
            return row
        }
        for row in rows.sorted(by: { $0.title.localizedStandardCompare($1.title) == .orderedAscending }) {
            menu.addItem(row)
        }
        return menu
    }

    @objc private func changeSleep(_ sender: NSMenuItem) {
        guard !changingSleep, let disabled = sender.representedObject as? Bool else { return }
        changingSleep = true
        Task {
            defer { changingSleep = false }
            do { try await systemSleep.setDisabled(disabled) }
            catch is CancellationError { return }
            catch { showError(error.localizedDescription) }
        }
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Battery Flow Keep Awake"
        alert.informativeText = message
        alert.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

private extension SleepRequest {
    @MainActor var application: NSRunningApplication? {
        if processName != "caffeinate" { return NSRunningApplication(processIdentifier: pid) }
        // A detached session may have lost its original parent. Avoid guessing its source.
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_ppid > 1,
              let parent = Int32(exactly: info.pbi_ppid) else { return nil }
        return NSRunningApplication(processIdentifier: parent)
    }

    var fallbackName: String {
        guard let processName, processName != "caffeinate", !processName.isEmpty else { return "Other Session" }
        return processName
    }
}
