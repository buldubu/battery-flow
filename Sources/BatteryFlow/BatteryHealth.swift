import Foundation
import Darwin

struct BatteryHealthSnapshot: Codable, Equatable, Sendable {
    var condition: String?
    var estimate: String?
    var maximumCapacityPercent: Int?
    var cycleCount: Int?
    var conditionUpdatedAt: Date?
    var capacityUpdatedAt: Date?
    var profiledCondition: String?
    var profiledConditionUpdatedAt: Date?
    var errorMessage: String?

    private static func serviceCondition(_ value: String?) -> Bool {
        ["Check Battery", "Permanent Battery Failure", "Service Recommended", "Service Battery",
         "Replace Soon", "Replace Now"].contains(value ?? "")
    }
    var needsService: Bool {
        Self.serviceCondition(condition) || Self.serviceCondition(profiledCondition) || estimate == "Poor"
    }
    var title: String {
        if needsService { return "Service recommended" }
        if let condition = Self.nonempty(condition) { return condition }
        if let condition = Self.nonempty(profiledCondition) {
            return condition == "Good" ? "Normal" : condition
        }
        switch estimate {
        case "Good": return "Normal"
        case "Fair": return "Reduced capacity"
        default: return "Health unavailable"
        }
    }
    var displayedConditionUpdatedAt: Date? {
        if Self.serviceCondition(profiledCondition) { return profiledConditionUpdatedAt }
        if Self.nonempty(condition) != nil || estimate == "Poor" { return conditionUpdatedAt }
        if Self.nonempty(profiledCondition) != nil { return profiledConditionUpdatedAt }
        return conditionUpdatedAt
    }
    var capacityText: String { maximumCapacityPercent.map { "\($0)% maximum capacity" } ?? "Maximum capacity unavailable" }

    static func nonempty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

struct ProfiledBatteryHealth: Equatable, Sendable {
    var maximumCapacityPercent: Int?
    var condition: String?
    var cycleCount: Int?
}

enum HealthReadError: LocalizedError {
    case failed(String)
    var errorDescription: String? { switch self { case let .failed(message): message } }
}

protocol HealthReading: Sendable {
    func readHealth() async throws -> ProfiledBatteryHealth
}

/// Runs only a fixed system tool in production. The injectable command also tests timeouts.
struct SystemProfilerHealthReader: HealthReading {
    func readHealth() async throws -> ProfiledBatteryHealth {
        let data: Data
        do {
            data = try await BoundedCommand.run(
                executable: "/usr/sbin/system_profiler", arguments: ["SPPowerDataType", "-json"], timeout: 10)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HealthReadError.failed("Battery health refresh failed or exceeded its time limit.")
        }
        return try Self.parse(from: data)
    }
    static func parse(from data: Data) throws -> ProfiledBatteryHealth {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let items = root?["SPPowerDataType"] as? [[String: Any]] ?? []
        for item in items where item["_name"] as? String == "spbattery_information" {
            guard let health = item["sppower_battery_health_info"] as? [String: Any] else { continue }
            return ProfiledBatteryHealth(
                maximumCapacityPercent: integer(health["sppower_battery_health_maximum_capacity"], range: 0...100),
                condition: BatteryHealthSnapshot.nonempty(health["sppower_battery_health"] as? String),
                cycleCount: integer(health["sppower_battery_cycle_count"], range: 0...100_000))
        }
        throw HealthReadError.failed("macOS did not provide battery health. Check Battery settings.")
    }
    static func maximumCapacity(from data: Data) throws -> Int {
        guard let capacity = try parse(from: data).maximumCapacityPercent else {
            throw HealthReadError.failed("macOS did not provide maximum capacity. Check Battery settings.")
        }
        return capacity
    }
    private static func integer(_ value: Any?, range: ClosedRange<Int>) -> Int? {
        if let numeric = value as? NSNumber {
            let number = numeric.doubleValue
            guard CFGetTypeID(numeric) != CFBooleanGetTypeID(), number.isFinite,
                  Double(range.lowerBound)...Double(range.upperBound) ~= number,
                  number.rounded() == number else { return nil }
            return Int(number)
        }
        if let string = value as? String,
           let number = Int(string.trimmingCharacters(in: CharacterSet(charactersIn: "% ").union(.whitespacesAndNewlines))),
           range.contains(number) { return number }
        return nil
    }
}

enum BoundedCommandError: LocalizedError, Equatable {
    case failed(Int32)
    case timedOut
    var errorDescription: String? {
        switch self {
        case let .failed(status): "Command exited with status \(status)."
        case .timedOut: "Command exceeded its time limit."
        }
    }
}

enum BoundedCommand {
    private final class Runner: @unchecked Sendable {
        private let lock = NSLock()
        private let process = Process()
        private let output = Pipe()
        private var watchdog: DispatchWorkItem?
        private var stdoutData = Data()
        private var exitStatus: Int32?
        private var didFinishReading = false
        private var started = false
        private var timedOut = false
        private var cancelled = false
        private var finished = false
        private var continuation: CheckedContinuation<Data, any Error>?

        func start(executable: String, arguments: [String], timeout: TimeInterval,
                   continuation: CheckedContinuation<Data, any Error>) {
            let alreadyCancelled = lock.withLock { () -> Bool in
                if finished { return true }
                self.continuation = continuation
                return cancelled
            }
            if alreadyCancelled {
                try? output.fileHandleForReading.close()
                resume(with: .failure(CancellationError()))
                return
            }

            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice

            // Register terminationHandler before run(); never call Process.waitUntilExit()
            // across threads because NSConcreteTask's CFRunLoop wait can deadlock if the child exits early.
            process.terminationHandler = { [self] finishedProcess in
                let status = finishedProcess.terminationStatus
                let ready = lock.withLock { () -> Bool in
                    exitStatus = status
                    return didFinishReading
                }
                if ready { complete() }
            }

            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                try? output.fileHandleForReading.close()
                resume(with: .failure(error))
                return
            }

            let cancelledDuringLaunch = lock.withLock { () -> Bool in
                started = true
                return cancelled
            }
            if cancelledDuringLaunch {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    self?.terminateProcess(isTimeout: false, grace: 0.25)
                    try? self?.output.fileHandleForReading.close()
                }
                return
            }

            let grace = min(0.25, timeout / 2)
            let watchdog = DispatchWorkItem { [weak self] in
                self?.terminateProcess(isTimeout: true, grace: grace)
            }
            let shouldScheduleWatchdog = lock.withLock { () -> Bool in
                guard !finished && !cancelled else { return false }
                self.watchdog = watchdog
                return true
            }
            if shouldScheduleWatchdog {
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + max(0.01, timeout - grace), execute: watchdog)
            }

            // Drain stdout on a GCD utility thread rather than Swift's cooperative thread pool.
            DispatchQueue.global(qos: .utility).async { [self] in
                let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
                try? output.fileHandleForReading.close()
                let ready = lock.withLock { () -> Bool in
                    stdoutData = data
                    didFinishReading = true
                    return exitStatus != nil
                }
                if ready { complete() }
            }
        }

        func cancel() {
            let shouldTerminate = lock.withLock { () -> Bool in
                cancelled = true
                watchdog?.cancel()
                watchdog = nil
                // If start() hasn't marked `started` yet, start() will observe `cancelled` under lock.
                return started && !finished
            }
            if shouldTerminate {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    self?.terminateProcess(isTimeout: false, grace: 0.25)
                }
            }
        }

        private func terminateProcess(isTimeout: Bool, grace: TimeInterval) {
            let shouldKill = lock.withLock { () -> Bool in
                guard started && !finished else { return false }
                if isTimeout { timedOut = true }
                return true
            }
            guard shouldKill else { return }
            if process.isRunning {
                process.terminate()
                Thread.sleep(forTimeInterval: grace)
                if lock.withLock({ !finished }) && process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            // Always resume on timeout/cancellation even if a grandchild holds stdout open.
            resume(with: .failure(isTimeout ? BoundedCommandError.timedOut : CancellationError()))
        }

        private func complete() {
            let result: Result<Data, any Error> = lock.withLock {
                self.watchdog?.cancel()
                self.watchdog = nil
                if cancelled { return .failure(CancellationError()) }
                if timedOut { return .failure(BoundedCommandError.timedOut) }
                if exitStatus == 0 { return .success(stdoutData) }
                return .failure(BoundedCommandError.failed(exitStatus ?? -1))
            }
            resume(with: result)
        }

        private func resume(with result: Result<Data, any Error>) {
            let continuation = lock.withLock { () -> CheckedContinuation<Data, any Error>? in
                guard !finished else { return nil }
                finished = true
                self.watchdog?.cancel()
                self.watchdog = nil
                let pending = self.continuation
                self.continuation = nil
                return pending
            }
            continuation?.resume(with: result)
        }
    }

    static func run(executable: String, arguments: [String], timeout: TimeInterval) async throws -> Data {
        try Task.checkCancellation()
        let runner = Runner()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                runner.start(executable: executable, arguments: arguments, timeout: timeout, continuation: continuation)
            }
        } onCancel: {
            runner.cancel()
        }
    }
}

protocol MonitorClock: Sendable {
    var now: Date { get }
    func sleep(seconds: TimeInterval) async throws
}
struct SystemMonitorClock: MonitorClock {
    var now: Date { Date() }
    func sleep(seconds: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(seconds), tolerance: .seconds(min(seconds / 10, 3)))
    }
}
