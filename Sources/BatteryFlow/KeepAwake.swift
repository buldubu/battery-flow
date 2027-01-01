import Foundation
import IOKit.pwr_mgt

enum AwakeMode: String, CaseIterable {
    case idle = "-i"
    case display = "-di"

    init(savedValue: String?) {
        // Preserve the display choice from the former disk profiles.
        self = savedValue == "-i" || savedValue == "-ims" ? .idle : .display
    }

    var arguments: [String] {
        // Tie the assertion to Battery Flow even if the app is force-quit.
        [rawValue, "-w", String(ProcessInfo.processInfo.processIdentifier)]
    }
}

enum AwakeDuration: Equatable, Hashable, Sendable {
    case indefinite
    case minutes(Int)

    static let presets: [AwakeDuration] = [.indefinite, .minutes(30), .minutes(60), .minutes(120), .minutes(240)]

    var seconds: TimeInterval? {
        switch self {
        case .indefinite: nil
        case let .minutes(count): count > 0 ? TimeInterval(count * 60) : nil
        }
    }

    var title: String {
        switch self {
        case .indefinite:
            return "Indefinitely"
        case let .minutes(count):
            if count < 60 { return "\(count) Minutes" }
            let hours = count / 60
            return hours == 1 ? "1 Hour" : "\(hours) Hours"
        }
    }
}

@MainActor
final class AwakeSession {
    private let preferences: AppPreferences
    private let clock: any MonitorClock
    private let makeProcess: (AwakeMode) -> Process
    private var process: Process?
    private var runningMode: AwakeMode?
    private var timerTask: Task<Void, Never>?
    private(set) var duration: AwakeDuration = .indefinite
    private(set) var endsAt: Date?
    var onUnexpectedExit: (() -> Void)?
    var onSessionExpired: (() -> Void)?

    var mode: AwakeMode { preferences.awakeMode }
    var isActive: Bool { process?.isRunning == true }
    var pid: Int32? { process?.processIdentifier }

    init(preferences: AppPreferences, clock: any MonitorClock = SystemMonitorClock(),
         makeProcess: @escaping (AwakeMode) -> Process = { mode in
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        child.arguments = mode.arguments
        return child
    }) {
        self.preferences = preferences
        self.clock = clock
        self.makeProcess = makeProcess
    }

    func toggle() throws {
        if isActive { stop() }
        else { try start(duration: .indefinite) }
    }

    func start(duration newDuration: AwakeDuration = .indefinite) throws {
        if !isActive || runningMode != mode {
            try launch(mode)
        }
        scheduleExpiration(for: newDuration)
    }

    func start(until deadline: Date, duration originalDuration: AwakeDuration = .indefinite) throws {
        let remaining = deadline.timeIntervalSince(clock.now)
        guard remaining > 0 else { return }
        if !isActive || runningMode != mode {
            try launch(mode)
        }
        scheduleExpiration(seconds: remaining, duration: originalDuration, endsAt: deadline)
    }

    func select(_ newMode: AwakeMode) throws {
        guard newMode != mode || (isActive && runningMode != newMode) else { return }
        if isActive { try launch(newMode) }
        preferences.awakeMode = newMode
    }

    func remainingMinutes(at now: Date? = nil) -> Int? {
        guard isActive, let endsAt else { return nil }
        let remaining = endsAt.timeIntervalSince(now ?? clock.now)
        guard remaining > 0 else { return 0 }
        return Int(ceil(remaining / 60))
    }

    func stop() {
        timerTask?.cancel()
        timerTask = nil
        endsAt = nil
        duration = .indefinite
        runningMode = nil
        let previous = process
        process = nil
        if let previous, previous.isRunning { previous.terminate() }
    }

    private func launch(_ mode: AwakeMode) throws {
        let child = makeProcess(mode)
        child.terminationHandler = { [weak self] finished in
            Task { @MainActor in
                guard let self, self.process === finished else { return }
                self.timerTask?.cancel()
                self.timerTask = nil
                self.endsAt = nil
                self.duration = .indefinite
                self.runningMode = nil
                self.process = nil
                self.onUnexpectedExit?()
            }
        }
        // A failed replacement must leave the current session and preference intact.
        try child.run()
        let previous = process
        process = child
        runningMode = mode
        if let previous, previous.isRunning { previous.terminate() }
    }

    private func scheduleExpiration(for newDuration: AwakeDuration) {
        guard let seconds = newDuration.seconds else {
            timerTask?.cancel()
            timerTask = nil
            duration = newDuration
            endsAt = nil
            return
        }
        scheduleExpiration(seconds: seconds, duration: newDuration, endsAt: clock.now.addingTimeInterval(seconds))
    }

    private func scheduleExpiration(seconds: TimeInterval, duration newDuration: AwakeDuration, endsAt deadline: Date) {
        timerTask?.cancel()
        timerTask = nil
        duration = newDuration
        endsAt = deadline
        let clock = self.clock
        timerTask = Task { [weak self] in
            do { try await clock.sleep(seconds: seconds) } catch { return }
            guard let self, !Task.isCancelled, self.isActive else { return }
            self.stop()
            self.onSessionExpired?()
        }
    }
}

struct SystemSleep: Sendable {
    typealias Command = @Sendable (String, [String], TimeInterval) async throws -> Data
    var run: Command = BoundedCommand.run

    enum ChangeError: LocalizedError {
        case notVerified
        var errorDescription: String? {
            "Could not confirm the new sleep setting. Reopen the menu to check."
        }
    }

    func disabled() async -> Bool? {
        guard let data = try? await run("/usr/bin/pmset", ["-g"], 3) else { return nil }
        let output = String(decoding: data, as: UTF8.self)
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.first == "SleepDisabled" else { continue }
            guard parts.count == 2 else { return nil }
            switch parts[1] {
            case "1": return true
            case "0": return false
            default: return nil
            }
        }
        // A Mac with no override can omit SleepDisabled entirely.
        return output.contains("Currently in use:") ? false : nil
    }

    func setDisabled(_ disabled: Bool) async throws {
        // Ignore cached sudo credentials. A single change never installs a passwordless rule.
        let arguments = ["-n", "-k", "/usr/bin/pmset", "-a", "disablesleep", disabled ? "1" : "0"]
        do { _ = try await run("/usr/bin/sudo", arguments, 5) }
        catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            try await LidPermissions(run: run).changeSleep(disabled)
        }
        guard await self.disabled() == disabled else { throw ChangeError.notVerified }
    }

    /// Attempts to change system sleep using only passwordless sudo without prompting.
    func setDisabledNoninteractively(_ disabled: Bool) async -> Bool {
        let arguments = ["-n", "-k", "/usr/bin/pmset", "-a", "disablesleep", disabled ? "1" : "0"]
        guard (try? await run("/usr/bin/sudo", arguments, 5)) != nil else { return false }
        return await self.disabled() == disabled
    }

    /// Attempts to re-enable system sleep using only passwordless sudo without prompting.
    func allowSleepNoninteractively() async -> Bool {
        await setDisabledNoninteractively(false)
    }
}

struct SleepRequest: Equatable, Sendable {
    enum Scope: String, Sendable {
        case mac = "Mac"
        case display = "Display"
        case both = "Mac and display"
        case adapter = "Mac on power adapter"
    }

    let pid: Int32
    let processName: String?
    let scope: Scope

    static func current(excluding sessionPID: Int32?) async -> [SleepRequest]? {
        var assertions: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&assertions) == kIOReturnSuccess,
              let byPID = assertions?.takeRetainedValue() as? [Int32: [[String: Any]]] else { return nil }
        return requests(in: byPID, excluding: sessionPID)
    }

    static func requests(in byPID: [Int32: [[String: Any]]], excluding sessionPID: Int32?) -> [SleepRequest] {
        byPID.compactMap { pid, rows in
            guard pid != sessionPID, pid != ProcessInfo.processInfo.processIdentifier else { return nil }
            let name = rows.compactMap { $0["Process Name"] as? String }.first { !$0.isEmpty }
            // The power manager holds its own assertion while the screen is lit.
            guard name != "powerd" else { return nil }
            let types = Set(rows.compactMap { row -> String? in
                guard let level = row[kIOPMAssertionLevelKey] as? Int, level > 0 else { return nil }
                return row[kIOPMAssertionTypeKey] as? String
            })
            let display = types.contains(kIOPMAssertionTypePreventUserIdleDisplaySleep)
                || types.contains(kIOPMAssertionTypeNoDisplaySleep)
            let mac = types.contains(kIOPMAssertionTypePreventUserIdleSystemSleep)
                || types.contains(kIOPMAssertionTypeNoIdleSleep)
            let scope: Scope
            if display { scope = mac ? .both : .display }
            else if mac { scope = .mac }
            else if types.contains(kIOPMAssertionTypePreventSystemSleep) { scope = .adapter }
            else { return nil }
            return SleepRequest(pid: pid, processName: name, scope: scope)
        }
    }
}
