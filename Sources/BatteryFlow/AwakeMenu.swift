import AppKit
import Combine

struct LowBatteryGuardAction: Equatable, Sendable {
    var stoppedSession: Bool
    var reenabledSystemSleep: Bool
    var systemSleepRemainsDisabled: Bool
    var tookAction: Bool { stoppedSession || reenabledSystemSleep || systemSleepRemainsDisabled }
    var canAutoRestore: Bool { stoppedSession || reenabledSystemSleep }
}

struct LowBatteryRestoreAction: Equatable, Sendable {
    var restoredSession: Bool
    var restoredSystemSleep: Bool
    var systemSleepRestoreFailed: Bool
    var tookAction: Bool { restoredSession || restoredSystemSleep || systemSleepRestoreFailed }
}

private struct SuspendedAwakeState: Equatable {
    var restoreSession: Bool
    var sessionDuration: AwakeDuration
    var sessionEndsAt: Date?
    var restoreLidSleepDisabled: Bool
    var isEmpty: Bool { !restoreSession && !restoreLidSleepDisabled }
}

@MainActor
final class AwakeMenu: NSObject, ObservableObject {
    @Published private(set) var lidSleepDisabled = false
    @Published private(set) var isSessionActive = false
    @Published private(set) var sessionEndsAt: Date?
    var thermalLevel: ThermalLevel = .nominal { didSet { updateIcon() } }
    var isLidDimmingAvailable: Bool { lidBrightness != nil }
    var isLidClosed: Bool? { lidBrightness?.isLidClosed }

    private let preferences: AppPreferences
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let session: AwakeSession
    private var lidBrightness: LidBrightness?
    private let systemSleep: SystemSleep
    private var sleepObserver: SystemSleepObserver?
    private var subscriptions = Set<AnyCancellable>()
    private var suspendedState: SuspendedAwakeState?
    private var showingMenu = false
    private var changingSleep = false

    init(preferences: AppPreferences, systemSleep: SystemSleep = SystemSleep()) {
        self.preferences = preferences
        self.systemSleep = systemSleep
        session = AwakeSession(preferences: preferences)
        super.init()
        lidBrightness = DisplayBrightness.builtIn.flatMap { display in
            let brightness = LidBrightness(preferences: preferences, display: display, shouldDim: { [weak self] in
                guard let self else { return true }
                return !self.preferences.dimOnlyWhenSleepDisabled || self.lidSleepDisabled
            })
            return brightness.start() ? brightness : nil
        }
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
            self?.syncSessionState()
            self?.showError("Keep Awake ended unexpectedly.")
        }
        session.onSessionExpired = { [weak self] in
            self?.syncSessionState()
        }
        preferences.$dimOnLidClose.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.lidBrightness?.recheck(immediate: true) }
        }.store(in: &subscriptions)
        preferences.$dimOnlyWhenSleepDisabled.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.lidBrightness?.recheck(immediate: true) }
        }.store(in: &subscriptions)
        preferences.$lowBatteryGuardEnabled.dropFirst().sink { [weak self] enabled in
            guard !enabled else { return }
            Task { @MainActor [weak self] in
                self?.suspendedState = nil
                self?.updateIcon()
            }
        }.store(in: &subscriptions)
        sleepObserver = SystemSleepObserver { [weak self] in
            Task { @MainActor [weak self] in await self?.refreshLidSleepStatus() }
        }
        syncSessionState()
        Task { @MainActor [weak self] in await self?.refreshLidSleepStatus() }
        if CommandLine.arguments.contains("--keep-awake") {
            Task { @MainActor [weak self] in self?.toggleSession() }
        }
    }

    func stop() {
        suspendedState = nil
        sleepObserver?.stop()
        sleepObserver = nil
        lidBrightness?.stop()
        session.stop()
        syncSessionState()
    }

    func setKeepDisplayOn(_ enabled: Bool) {
        do { try session.select(enabled ? .display : .idle) }
        catch { showError("Could not change the display setting. \(error.localizedDescription)") }
        syncSessionState()
    }

    func refreshLidSleepStatus() async {
        if let disabled = await systemSleep.disabled() {
            let changed = lidSleepDisabled != disabled
            lidSleepDisabled = disabled
            if changed { lidBrightness?.recheck(immediate: true) }
            updateIcon()
        }
    }

    func enforceLowBatteryGuard() async -> LowBatteryGuardAction {
        let wasActive = session.isActive
        let savedDuration = session.duration
        let savedEndsAt = session.endsAt
        if wasActive {
            session.stop()
            syncSessionState()
        }
        let currentDisabled = await systemSleep.disabled() ?? lidSleepDisabled
        lidSleepDisabled = currentDisabled
        var reenabled = false
        var remainsDisabled = false
        if currentDisabled {
            if await systemSleep.allowSleepNoninteractively() {
                lidSleepDisabled = false
                reenabled = true
                lidBrightness?.recheck(immediate: true)
            } else {
                remainsDisabled = true
            }
        }
        if wasActive || reenabled {
            suspendedState = SuspendedAwakeState(
                restoreSession: wasActive,
                sessionDuration: savedDuration,
                sessionEndsAt: savedEndsAt,
                restoreLidSleepDisabled: reenabled
            )
        }
        updateIcon()
        return LowBatteryGuardAction(
            stoppedSession: wasActive,
            reenabledSystemSleep: reenabled,
            systemSleepRemainsDisabled: remainsDisabled
        )
    }

    func restoreAfterLowBatteryGuard(now: Date = Date()) async -> LowBatteryRestoreAction {
        guard let state = suspendedState else {
            return LowBatteryRestoreAction(restoredSession: false, restoredSystemSleep: false, systemSleepRestoreFailed: false)
        }
        suspendedState = nil
        var restoredSession = false
        if state.restoreSession && !session.isActive {
            if let endsAt = state.sessionEndsAt {
                if endsAt > now {
                    restoredSession = (try? session.start(until: endsAt, duration: state.sessionDuration)) != nil
                }
            } else {
                restoredSession = (try? session.start(duration: .indefinite)) != nil
            }
            if restoredSession { syncSessionState() }
        }
        var restoredSystemSleep = false
        var systemSleepRestoreFailed = false
        if state.restoreLidSleepDisabled {
            if await systemSleep.setDisabledNoninteractively(true) {
                lidSleepDisabled = true
                restoredSystemSleep = true
                lidBrightness?.recheck(immediate: true)
            } else {
                systemSleepRestoreFailed = true
            }
        }
        updateIcon()
        return LowBatteryRestoreAction(
            restoredSession: restoredSession,
            restoredSystemSleep: restoredSystemSleep,
            systemSleepRestoreFailed: systemSleepRestoreFailed
        )
    }

    private func clearSuspendedSession() {
        suspendedState?.restoreSession = false
        if suspendedState?.isEmpty == true { suspendedState = nil }
    }

    private func clearSuspendedLidSleep() {
        suspendedState?.restoreLidSleepDisabled = false
        if suspendedState?.isEmpty == true { suspendedState = nil }
    }

    private func syncSessionState() {
        isSessionActive = session.isActive
        sessionEndsAt = session.endsAt
        updateIcon()
    }

    private func updateIcon() {
        guard let button = item.button else { return }
        let active = session.isActive
        let timerNote = session.remainingMinutes().map { ", \(ReadingFormat.duration(minutes: $0)) left" } ?? ""
        let lidNote = lidSleepDisabled ? ", lid sleep disabled system-wide" : ""
        let pausedNote = suspendedState != nil ? ", paused for low battery" : ""
        let thermalNote = thermalLevel.isElevated ? ", \(thermalLevel.title.lowercased())" : ""
        let label = "Battery Flow Keep Awake, \(active ? "on" : "off")\(timerNote)\(lidNote)\(pausedNote)\(thermalNote)"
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
        clearSuspendedSession()
        do { try session.toggle() }
        catch { showError("Could not start Keep Awake. \(error.localizedDescription)") }
        syncSessionState()
    }

    @objc private func selectDuration(_ sender: NSMenuItem) {
        guard let duration = sender.representedObject as? AwakeDuration else { return }
        clearSuspendedSession()
        do { try session.start(duration: duration) }
        catch { showError("Could not start Keep Awake. \(error.localizedDescription)") }
        syncSessionState()
    }

    @objc private func toggleDisplay() {
        setKeepDisplayOn(session.mode != .display)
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
                lidBrightness?.recheck(immediate: true)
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

        if thermalLevel.isElevated {
            let thermal = add(thermalLevel.title, symbol: "exclamationmark.triangle.fill")
            let note = lidSleepDisabled ? "Consider allowing sleep or opening the lid" : "macOS is throttling due to heat"
            if #available(macOS 14.4, *) { thermal.subtitle = note }
            else { thermal.toolTip = note }
            menu.addItem(.separator())
        }

        if suspendedState != nil {
            let paused = add("Paused for Low Battery", symbol: "battery.25percent")
            let note = "Will resume on power above \(preferences.lowBatteryGuardPercent)%"
            if #available(macOS 14.4, *) { paused.subtitle = note }
            else { paused.toolTip = note }
            menu.addItem(.separator())
        }

        let awake = add("Keep Mac Awake", symbol: "cup.and.saucer", action: #selector(toggleSession))
        awake.state = session.isActive ? .on : .off
        if let minutes = session.remainingMinutes() {
            let note = "\(ReadingFormat.duration(minutes: minutes)) remaining"
            if #available(macOS 14.4, *) { awake.subtitle = note }
            else { awake.toolTip = note }
        }

        let durationRow = add("Keep Awake For", symbol: "timer")
        durationRow.submenu = durationMenu()
        durationRow.isEnabled = true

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
            if preferences.dimOnlyWhenSleepDisabled {
                let note = "Only when lid sleep is disabled"
                if #available(macOS 14.4, *) { row.subtitle = note }
                else { row.toolTip = note }
            } else {
                row.toolTip = "Set the built-in display to 0% brightness when the lid closes and restore it when it opens."
            }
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

    private func durationMenu() -> NSMenu {
        let menu = NSMenu(title: "Keep Awake For")
        for preset in AwakeDuration.presets {
            let row = menu.addItem(withTitle: preset.title, action: #selector(selectDuration(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = preset
            row.state = session.isActive && session.duration == preset ? .on : .off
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
        clearSuspendedLidSleep()
        changingSleep = true
        Task {
            defer { changingSleep = false }
            do {
                try await systemSleep.setDisabled(disabled)
                lidSleepDisabled = disabled
                lidBrightness?.recheck(immediate: true)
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

/// Watches wake and power-management config notifications so external `pmset` changes update the badge.
@MainActor
private final class SystemSleepObserver {
    nonisolated private static let configNotification = "com.apple.system.powermanagement.powermanagementconfig"

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        let onChange: @MainActor () -> Void
        let center: CFNotificationCenter
        var wakeToken: NSObjectProtocol?
        var stopped = false

        init(onChange: @escaping @MainActor () -> Void, center: CFNotificationCenter) {
            self.onChange = onChange
            self.center = center
        }

        var isStopped: Bool { lock.withLock { stopped } }

        func stop() {
            let token = lock.withLock { () -> NSObjectProtocol? in
                guard !stopped else { return nil }
                stopped = true
                let existing = wakeToken
                wakeToken = nil
                return existing
            }
            CFNotificationCenterRemoveObserver(center, Unmanaged.passUnretained(self).toOpaque(),
                                               CFNotificationName(SystemSleepObserver.configNotification as CFString), nil)
            if let token { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        }
    }

    private let state: State

    init(onChange: @escaping @MainActor () -> Void,
         center: CFNotificationCenter = CFNotificationCenterGetDarwinNotifyCenter()) {
        let state = State(onChange: onChange, center: center)
        self.state = state
        let context = Unmanaged.passUnretained(state).toOpaque()
        CFNotificationCenterAddObserver(center, context, { _, context, _, _, _ in
            guard let context else { return }
            let state = Unmanaged<State>.fromOpaque(context).takeUnretainedValue()
            guard !state.isStopped else { return }
            Task { @MainActor in
                guard !state.isStopped else { return }
                state.onChange()
            }
        }, Self.configNotification as CFString, nil, .deliverImmediately)
        state.wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak state] _ in
            guard let state, !state.isStopped else { return }
            Task { @MainActor in
                guard !state.isStopped else { return }
                state.onChange()
            }
        }
    }

    deinit { state.stop() }
    func stop() { state.stop() }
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
