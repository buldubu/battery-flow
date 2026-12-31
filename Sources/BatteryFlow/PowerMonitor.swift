import Foundation
import SwiftUI
import AppKit
import IOKit
import IOKit.ps

@MainActor
final class PowerMonitor: ObservableObject {
    @Published private(set) var snapshot = PowerSnapshot.empty
    @Published private(set) var health = BatteryHealthSnapshot()
    @Published private(set) var isRefreshingHealth = false
    @Published private(set) var isLowPowerMode = false
    @Published private(set) var thermalLevel: ThermalLevel = .nominal
    let history: HistoryStore
    private let reader: any TelemetryReading
    private let healthReader: any HealthReading
    private let clock: any MonitorClock
    private let preferences: AppPreferences?
    private var pollingTask: Task<Void, Never>?
    private var healthTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var events: PowerEvents?
    private var panelVisible = false
    private var suspended = false
    private var isRunning = false
    private var isReading = false
    private var refreshPending = false
    private var healthAttempt: Date?
    private var transitionUntil: Date?
    private var powerTransitionPending = false
    private var awaitingPowerSince: Date?
    private var powerFreshness = PowerSampleFreshness()
    private var powerPresentation = PowerPresentation()

    init(history: HistoryStore, reader: any TelemetryReading = BatteryTelemetryReader(),
         healthReader: any HealthReading = SystemProfilerHealthReader(), clock: any MonitorClock = SystemMonitorClock(),
         preferences: AppPreferences? = nil) {
        self.history = history
        self.reader = reader
        self.healthReader = healthReader
        self.clock = clock
        self.preferences = preferences
        if let cached = preferences?.cachedHealth { health = cached }
    }

    static func interval(panelVisible: Bool, lowPowerMode: Bool) -> TimeInterval {
        panelVisible ? (lowPowerMode ? 2 : 1) : (lowPowerMode ? 60 : 30)
    }

    func start(observeSystem: Bool = true) {
        guard !isRunning else { return }
        isRunning = true
        if observeSystem {
            isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
            thermalLevel = ThermalLevel(ProcessInfo.processInfo.thermalState)
            events = PowerEvents(onPowerChange: { [weak self] in self?.powerChanged() },
                onBatteryUpdate: { [weak self] in self?.powerInformationChanged() },
                onModeChange: { [weak self] in self?.setLowPowerMode(ProcessInfo.processInfo.isLowPowerModeEnabled) },
                onThermalChange: { [weak self] in self?.setThermalLevel(ThermalLevel(ProcessInfo.processInfo.thermalState)) },
                onSleep: { [weak self] in self?.setSleeping(true) },
                onWake: { [weak self] in self?.setSleeping(false) })
        }
        Task { [weak self] in await self?.history.load() }
        refreshHealth()
        reschedule()
    }

    func stop() {
        isRunning = false
        pollingTask?.cancel()
        healthTask?.cancel()
        eventTask?.cancel()
        eventTask = nil
        transitionUntil = nil
        powerTransitionPending = false
        awaitingPowerSince = nil
        events?.stop()
        events = nil
    }

    func setPanelVisible(_ visible: Bool) {
        guard visible != panelVisible else { return }
        panelVisible = visible
        reschedule()
    }

    func setLowPowerMode(_ enabled: Bool) {
        guard isLowPowerMode != enabled else { return }
        isLowPowerMode = enabled
        reschedule()
    }

    func setThermalLevel(_ level: ThermalLevel) {
        guard thermalLevel != level else { return }
        thermalLevel = level
    }

    func setSleeping(_ asleep: Bool) {
        suspended = asleep
        if asleep {
            powerFreshness.invalidate()
            powerPresentation.reset()
            pollingTask?.cancel()
            eventTask?.cancel()
            eventTask = nil
            transitionUntil = nil
            powerTransitionPending = false
            snapshot = snapshot.stale(message: "Waiting for the Mac to wake.")
        } else {
            awaitingPowerSince = nil
            snapshot = snapshot.stale(message: "Refreshing after wake.")
            reschedule()
        }
    }

    func refresh() async {
        guard !suspended else { return }
        guard !isReading else { refreshPending = true; return }
        isReading = true
        defer {
            isReading = false
            if refreshPending && isRunning && !suspended {
                refreshPending = false
                Task { [weak self] in await self?.refresh() }
            }
        }
        repeat {
            refreshPending = false
            do {
                var raw = try await reader.read()
                guard !Task.isCancelled, !suspended else { return }
                raw.timestamp = clock.now
                let sourceChanged = snapshot.externalConnected.flatMap { previous in
                    raw.externalConnected.map { previous != $0 }
                } ?? false
                let chargingChanged = snapshot.isCharging.flatMap { previous in
                    raw.isCharging.map { previous != $0 }
                } ?? false
                if sourceChanged || chargingChanged {
                    awaitingPowerSince = nil
                    beginTransitionSampling(reset: true)
                }
                let next = powerFreshness.snapshot(from: raw)
                snapshot = powerPresentation.present(next)
                if snapshot.isAwaitingPowerData {
                    if awaitingPowerSince == nil { awaitingPowerSince = clock.now }
                } else {
                    awaitingPowerSince = nil
                }
                if raw.healthCondition != nil || raw.healthEstimate != nil {
                    health.condition = BatteryHealthSnapshot.nonempty(raw.healthCondition)
                    health.estimate = BatteryHealthSnapshot.nonempty(raw.healthEstimate)
                    health.conditionUpdatedAt = raw.timestamp
                }
                if let cycles = next.cycleCount { health.cycleCount = cycles }
                await history.record(next)
            } catch {
                if !Task.isCancelled {
                    powerPresentation.reset()
                    snapshot = snapshot.stale(message: error.localizedDescription)
                    // Persistence retries and retention also continue during telemetry failure.
                    await history.retry()
                }
            }
            if isRunning { refreshHealth() }
        } while refreshPending && !suspended && !Task.isCancelled
    }

    func refreshHealth(force: Bool = false) {
        guard !isRefreshingHealth else { return }
        guard force || healthAttempt.map({
            let elapsed = clock.now.timeIntervalSince($0)
            return elapsed < 0 || elapsed >= 3600
        }) ?? true else { return }
        healthAttempt = clock.now
        isRefreshingHealth = true
        let healthReader = self.healthReader
        healthTask = Task { [weak self] in
            defer { self?.isRefreshingHealth = false }
            do {
                let report = try await healthReader.readHealth()
                guard !Task.isCancelled, let self else { return }
                if let percent = report.maximumCapacityPercent {
                    health.maximumCapacityPercent = percent
                    health.capacityUpdatedAt = clock.now
                    health.errorMessage = nil
                } else {
                    health.errorMessage = "macOS did not provide maximum capacity on this refresh."
                }
                if let condition = report.condition {
                    // The detailed OS report can retain a service warning while IOPS temporarily says Good.
                    health.profiledCondition = condition
                    health.profiledConditionUpdatedAt = clock.now
                }
                if let cycles = report.cycleCount { health.cycleCount = cycles }
                preferences?.cachedHealth = health
            } catch {
                guard !Task.isCancelled else { return }
                self?.health.errorMessage = error.localizedDescription
            }
        }
    }

    private func reschedule() {
        guard isRunning, !suspended else { return }
        pollingTask?.cancel()
        let clock = self.clock
        pollingTask = Task { [weak self] in
            await self?.refresh()
            while !Task.isCancelled {
                guard let interval = self?.pollingInterval else { break }
                do { try await clock.sleep(seconds: interval) } catch { break }
                guard !Task.isCancelled else { break }
                await self?.refresh()
            }
        }
    }
    private var pollingInterval: TimeInterval {
        let normal = Self.interval(panelVisible: panelVisible, lowPowerMode: isLowPowerMode)
        let fast = isLowPowerMode ? 2.0 : 1.0
        if snapshot.isAwaitingPowerData {
            if let since = awaitingPowerSince, clock.now.timeIntervalSince(since) >= PowerPresentation.cachedPowerLifetime {
                return normal
            }
            return min(normal, fast)
        }
        if let deadline = transitionUntil, clock.now < deadline { return min(normal, fast) }
        // In hidden Low Power Mode (60s polling), a poll landing just under 60s skips history recording.
        // Schedule a short catch-up rather than waiting another full 60s and creating a 120s graph gap.
        if normal >= HistoryPersistence.sampleInterval,
           let remaining = history.secondsUntilNextRecord(at: clock.now),
           remaining <= 5 {
            return remaining + 0.25
        }
        return normal
    }

    private func beginTransitionSampling(reset: Bool = false) {
        // Do not extend an active window for duplicate power notifications.
        if reset || (transitionUntil.map({ clock.now >= $0 }) ?? true) {
            transitionUntil = clock.now.addingTimeInterval(45)
        }
    }

    func powerChanged() {
        schedulePowerRefresh(sourceChanged: true)
    }
    func powerInformationChanged() { schedulePowerRefresh(sourceChanged: false) }

    private func schedulePowerRefresh(sourceChanged: Bool) {
        guard !suspended, isRunning else { return }
        powerTransitionPending = powerTransitionPending || sourceChanged
        guard eventTask == nil else { return }
        let clock = self.clock
        eventTask = Task { [weak self] in
            do { try await clock.sleep(seconds: 0.5) } catch { return }
            self?.eventTask = nil
            guard !Task.isCancelled else { return }
            guard let self else { return }
            if powerTransitionPending { beginTransitionSampling() }
            powerTransitionPending = false
            reschedule()
        }
    }
}

@MainActor
final class PowerEvents {
    nonisolated static let chargingIconographyNotification = "com.apple.system.powersources.chargingiconography"
    nonisolated private static let immediateNotificationNames = [
        kIOPSNotifyPowerSource,
        chargingIconographyNotification
    ]

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        let onPowerChange: @MainActor () -> Void
        let onBatteryUpdate: @MainActor () -> Void
        let powerNotificationCenter: CFNotificationCenter
        var source: CFRunLoopSource?
        var interestPort: IONotificationPortRef?
        var interestNotification: io_object_t = IO_OBJECT_NULL
        var tokens: [(NotificationCenter, NSObjectProtocol)] = []
        var stopped = false

        init(onPowerChange: @escaping @MainActor () -> Void, onBatteryUpdate: @escaping @MainActor () -> Void,
             powerNotificationCenter: CFNotificationCenter) {
            self.onPowerChange = onPowerChange
            self.onBatteryUpdate = onBatteryUpdate
            self.powerNotificationCenter = powerNotificationCenter
        }

        var isStopped: Bool { lock.withLock { stopped } }

        func stop() {
            let (source, port, notification, tokens) = lock.withLock {
                () -> (CFRunLoopSource?, IONotificationPortRef?, io_object_t, [(NotificationCenter, NSObjectProtocol)]) in
                guard !stopped else { return (nil, nil, IO_OBJECT_NULL, []) }
                stopped = true
                let result = (self.source, self.interestPort, self.interestNotification, self.tokens)
                self.source = nil
                self.interestPort = nil
                self.interestNotification = IO_OBJECT_NULL
                self.tokens = []
                return result
            }
            for name in PowerEvents.immediateNotificationNames {
                CFNotificationCenterRemoveObserver(powerNotificationCenter, Unmanaged.passUnretained(self).toOpaque(),
                    CFNotificationName(name as CFString), nil)
            }
            if let source { CFRunLoopSourceInvalidate(source) }
            if notification != IO_OBJECT_NULL { IOObjectRelease(notification) }
            if let port { IONotificationPortDestroy(port) }
            for (center, token) in tokens { center.removeObserver(token) }
        }
    }

    private let state: State

    init(onPowerChange: @escaping @MainActor () -> Void, onBatteryUpdate: @escaping @MainActor () -> Void,
         onModeChange: @escaping @MainActor () -> Void,
         onThermalChange: @escaping @MainActor () -> Void = {},
         onSleep: @escaping @MainActor () -> Void, onWake: @escaping @MainActor () -> Void,
         powerNotificationCenter: CFNotificationCenter = CFNotificationCenterGetDarwinNotifyCenter()) {
        let state = State(onPowerChange: onPowerChange, onBatteryUpdate: onBatteryUpdate,
                          powerNotificationCenter: powerNotificationCenter)
        self.state = state
        let context = Unmanaged.passUnretained(state).toOpaque()
        for name in Self.immediateNotificationNames {
            CFNotificationCenterAddObserver(powerNotificationCenter, context, { _, context, _, _, _ in
                guard let context else { return }
                let state = Unmanaged<State>.fromOpaque(context).takeUnretainedValue()
                guard !state.isStopped else { return }
                Task { @MainActor in
                    guard !state.isStopped else { return }
                    state.onPowerChange()
                }
            }, name as CFString, nil, .deliverImmediately)
        }
        state.source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let state = Unmanaged<State>.fromOpaque(context).takeUnretainedValue()
            guard !state.isStopped else { return }
            Task { @MainActor in
                guard !state.isStopped else { return }
                state.onBatteryUpdate()
            }
        }, context)?.takeRetainedValue()
        if let source = state.source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
        // Observe AppleSmartBattery property updates directly so Charge Limit transitions
        // wake refreshes immediately without continuous 2-second hidden polling.
        if let port = IONotificationPortCreate(kIOMainPortDefault) {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            if service != IO_OBJECT_NULL {
                defer { IOObjectRelease(service) }
                var notification: io_object_t = IO_OBJECT_NULL
                let result = IOServiceAddInterestNotification(port, service, kIOGeneralInterest, { context, _, _, _ in
                    guard let context else { return }
                    let state = Unmanaged<State>.fromOpaque(context).takeUnretainedValue()
                    guard !state.isStopped else { return }
                    Task { @MainActor in
                        guard !state.isStopped else { return }
                        state.onBatteryUpdate()
                    }
                }, context, &notification)
                if result == KERN_SUCCESS {
                    state.interestPort = port
                    state.interestNotification = notification
                    let runLoopSource = IONotificationPortGetRunLoopSource(port).takeUnretainedValue()
                    CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
                } else {
                    IONotificationPortDestroy(port)
                }
            } else {
                IONotificationPortDestroy(port)
            }
        }
        observe(.default, name: .NSProcessInfoPowerStateDidChange, action: onModeChange)
        observe(.default, name: ProcessInfo.thermalStateDidChangeNotification, action: onThermalChange)
        observe(NSWorkspace.shared.notificationCenter, name: NSWorkspace.willSleepNotification, action: onSleep)
        observe(NSWorkspace.shared.notificationCenter, name: NSWorkspace.didWakeNotification, action: onWake)
    }
    deinit { state.stop() }
    private func observe(_ center: NotificationCenter, name: Notification.Name, action: @escaping @MainActor () -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak state] _ in
            guard let state, !state.isStopped else { return }
            Task { @MainActor in
                guard !state.isStopped else { return }
                action()
            }
        }
        state.tokens.append((center, token))
    }
    func stop() { state.stop() }
}
