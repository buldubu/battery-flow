import AppKit

@MainActor
final class AwakeMenu: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let session: AwakeSession
    private let lidBrightness: LidBrightness?
    private let systemSleep = SystemSleep()
    private var showingMenu = false
    private var changingSleep = false
    private var lidSleepDisabled = false

    init(preferences: AppPreferences) {
        session = AwakeSession(preferences: preferences)
        lidBrightness = DisplayBrightness.builtIn.flatMap { display in
            let brightness = LidBrightness(preferences: preferences, display: display)
            return brightness.start() ? brightness : nil
        }
        super.init()
        item.autosaveName = "BatteryFlowKeepAwake"
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Show Keep Awake Options") { [weak self] in
                self?.showMenu()
                return true
            }
        ])
        session.onUnexpectedExit = { [weak self] in
            self?.updateIcon()
            self?.showError("Keep Awake ended unexpectedly.")
        }
        updateIcon()
        Task { @MainActor [weak self] in await self?.refreshLidSleepStatus() }
        if CommandLine.arguments.contains("--keep-awake") {
            Task { @MainActor [weak self] in self?.toggleSession() }
        }
    }

    func stop() {
        lidBrightness?.stop()
        session.stop()
    }

    private func refreshLidSleepStatus() async {
        if let disabled = await systemSleep.disabled() {
            lidSleepDisabled = disabled
            updateIcon()
        }
    }

    private func updateIcon() {
        guard let button = item.button else { return }
        let active = session.isActive
        let lidNote = lidSleepDisabled ? ", lid sleep disabled system-wide" : ""
        let label = "Battery Flow Keep Awake, \(active ? "on" : "off")\(lidNote)"
        let help = lidSleepDisabled
            ? "System sleep is disabled even with the lid closed. Click to turn Keep Awake \(active ? "off" : "on"). Right-click for options."
            : "Click to turn Keep Awake \(active ? "off" : "on"). Right-click for options."
        let symbolName = active ? "cup.and.saucer.fill" : "cup.and.saucer"
        if lidSleepDisabled {
            button.image = Self.badgedCupImage(symbolName: symbolName, accessibilityDescription: label)
        } else {
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: label)
            button.image?.isTemplate = true
        }
        button.toolTip = "\(label)\n\(help)"
        button.setAccessibilityLabel(label)
        button.setAccessibilityHelp(help)
    }

    private static func badgedCupImage(symbolName: String, accessibilityDescription: String) -> NSImage {
        let size = NSSize(width: 22, height: 18)
        let image = NSImage(size: size, flipped: false) { bounds in
            if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .regular)) {
                let scale = min(18 / symbol.size.width, bounds.height / symbol.size.height)
                let drawSize = NSSize(width: symbol.size.width * scale, height: symbol.size.height * scale)
                symbol.draw(in: NSRect(x: (18 - drawSize.width) / 2, y: (bounds.height - drawSize.height) / 2,
                                       width: drawSize.width, height: drawSize.height))
            }
            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(x: 17, y: 12, width: 4.5, height: 4.5)).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    @objc private func clicked() {
        guard !showingMenu else { return }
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

    @objc private func toggleLidBrightness() {
        lidBrightness?.enabled.toggle()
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
            let resolvedDisabled = await disabled
            if let resolvedDisabled, resolvedDisabled != lidSleepDisabled {
                lidSleepDisabled = resolvedDisabled
                updateIcon()
            }
            let menu = makeMenu(disabled: resolvedDisabled, external: await external)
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
        if let lidBrightness {
            let row = add("Dim Display on Lid Close", symbol: "sun.min", action: #selector(toggleLidBrightness))
            row.state = lidBrightness.enabled ? .on : .off
            row.toolTip = "Set the built-in display to 0% brightness when the lid closes and restore it when it opens."
        } else {
            add("Lid Dimming Unavailable", symbol: "sun.min")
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
            do {
                try await systemSleep.setDisabled(disabled)
                lidSleepDisabled = disabled
                updateIcon()
            } catch is CancellationError { return }
            catch {
                await refreshLidSleepStatus()
                showError(error.localizedDescription)
            }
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
