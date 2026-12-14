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

@MainActor
final class AwakeSession {
    private let preferences: AppPreferences
    private let makeProcess: (AwakeMode) -> Process
    private var process: Process?
    var onUnexpectedExit: (() -> Void)?

    var mode: AwakeMode { preferences.awakeMode }
    var isActive: Bool { process?.isRunning == true }
    var pid: Int32? { process?.processIdentifier }

    init(preferences: AppPreferences, makeProcess: @escaping (AwakeMode) -> Process = { mode in
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        child.arguments = mode.arguments
        return child
    }) {
        self.preferences = preferences
        self.makeProcess = makeProcess
    }

    func toggle() throws {
        if isActive { stop() }
        else { try start(mode) }
    }

    func select(_ newMode: AwakeMode) throws {
        guard newMode != mode else { return }
        if isActive { try start(newMode) }
        preferences.awakeMode = newMode
    }

    func stop() {
        let previous = process
        process = nil
        if let previous, previous.isRunning { previous.terminate() }
    }

    private func start(_ mode: AwakeMode) throws {
        let child = makeProcess(mode)
        child.terminationHandler = { [weak self] finished in
            Task { @MainActor in
                guard let self, self.process === finished else { return }
                self.process = nil
                self.onUnexpectedExit?()
            }
        }
        // A failed replacement must leave the current session and preference intact.
        try child.run()
        stop()
        process = child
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
