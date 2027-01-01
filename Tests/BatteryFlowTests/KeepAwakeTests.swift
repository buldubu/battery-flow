import Foundation
import Testing
@testable import BatteryFlow

@MainActor
struct KeepAwakeTests {
    @Test func modesAndPreferences() {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        #expect(pref.value.awakeMode == .display)
        #expect(AwakeMode.allCases.map(\.rawValue) == ["-i", "-di"])
        for mode in AwakeMode.allCases {
            #expect(mode.arguments == [mode.rawValue, "-w", String(ProcessInfo.processInfo.processIdentifier)])
            pref.value.awakeMode = mode
            #expect(AppPreferences(defaults: pref.defaults).awakeMode == mode)
        }
        pref.defaults.set("-ims", forKey: "awakeMode")
        #expect(AppPreferences(defaults: pref.defaults).awakeMode == .idle)
        pref.defaults.set("-dims", forKey: "awakeMode")
        #expect(AppPreferences(defaults: pref.defaults).awakeMode == .display)
        pref.defaults.set("-u", forKey: "awakeMode")
        #expect(AppPreferences(defaults: pref.defaults).awakeMode == .display)
    }

    @Test func switchingModesAndStoppingOnlyOwnedProcesses() async throws {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        var children: [Process] = []
        let session = AwakeSession(preferences: pref.value) { mode in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: mode == .idle && !children.isEmpty ? "/nonexistent" : "/bin/sleep")
            process.arguments = ["10"]
            children.append(process)
            return process
        }
        defer { session.stop() }
        try session.select(.idle)
        #expect(!session.isActive && children.isEmpty)
        try session.toggle()
        try session.select(.idle)
        #expect(children.count == 1)
        #expect(session.isActive && session.pid == children.first?.processIdentifier)
        try session.select(.display)
        let previous = try #require(children.first)
        previous.waitUntilExit()
        await Task.yield()
        #expect(children.count == 2)
        #expect(session.isActive && session.pid == children.last?.processIdentifier)
        #expect(throws: (any Error).self) { try session.select(.idle) }
        #expect(session.mode == .display)
        #expect(session.isActive && session.pid == children[1].processIdentifier)
        try session.toggle()
        children[1].waitUntilExit()
        #expect(!session.isActive && session.pid == nil)
        #expect(!AwakeSession(preferences: pref.value).isActive)
    }

    @Test func unexpectedExitClearsSession() async throws {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let session = AwakeSession(preferences: pref.value) { _ in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            return process
        }
        var notified = false
        session.onUnexpectedExit = { notified = true }
        try session.toggle()
        for _ in 0..<100 where !notified { try await Task.sleep(for: .milliseconds(10)) }
        #expect(notified && session.pid == nil)
    }

    @Test func timedSessionExpiresCleanlyAndPreservesTimerAcrossModeSwitch() async throws {
        let pref = TestPreferences()
        defer { pref.cleanup() }
        let clock = ManualPollingClock()
        var spawned = 0
        let session = AwakeSession(preferences: pref.value, clock: clock) { _ in
            spawned += 1
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["10"]
            return process
        }
        defer { session.stop() }
        var expired = false
        var unexpected = false
        session.onSessionExpired = { expired = true }
        session.onUnexpectedExit = { unexpected = true }

        try session.start(duration: .minutes(30))
        for _ in 0..<50 where clock.intervals.isEmpty { await Task.yield() }
        #expect(session.isActive)
        #expect(session.duration == .minutes(30))
        #expect(session.remainingMinutes(at: clock.now) == 30)
        #expect(clock.intervals == [1800])

        // Switching mode mid-timer keeps the expiration time intact.
        clock.advance(600)
        #expect(session.remainingMinutes(at: clock.now) == 20)
        try session.select(.idle)
        #expect(spawned == 2)
        #expect(session.remainingMinutes(at: clock.now) == 20)

        // Switching duration while already running does not respawn caffeinate.
        try session.start(duration: .minutes(60))
        for _ in 0..<50 where clock.intervals != [3600] { await Task.yield() }
        #expect(spawned == 2)
        #expect(session.remainingMinutes(at: clock.now) == 60)

        clock.advance(3600)
        for _ in 0..<100 where !expired { await Task.yield() }
        #expect(expired && !unexpected && !session.isActive && session.endsAt == nil)

        // Restoring a timed session before its deadline resumes for the remaining duration;
        // an already-expired deadline must not restart caffeinate.
        try session.start(until: clock.now.addingTimeInterval(-60), duration: .minutes(30))
        #expect(!session.isActive)

        let resumeDeadline = clock.now.addingTimeInterval(900)
        try session.start(until: resumeDeadline, duration: .minutes(30))
        for _ in 0..<50 where clock.intervals != [900] { await Task.yield() }
        #expect(session.isActive && session.endsAt == resumeDeadline && session.remainingMinutes(at: clock.now) == 15)
        expired = false
        clock.advance(900)
        for _ in 0..<100 where !expired { await Task.yield() }
        #expect(expired && !session.isActive)
    }
}

struct SystemSleepTests {
    @Test func readsOnlyTheSystemOverride() async {
        for (output, expected) in [
            ("System-wide power settings:\n SleepDisabled\t\t1\nCurrently in use:\n sleep 0", true),
            ("  SleepDisabled 0\n sleep 1 (sleep prevented by caffeinate)", false),
            ("Currently in use:\n sleep 0", false),
            ("Currently in use:\n SleepDisabled 10", nil),
            ("", nil)
        ] as [(String, Bool?)] {
            let service = SystemSleep(run: { path, arguments, _ in
                #expect(path == "/usr/bin/pmset" && arguments == ["-g"])
                return Data(output.utf8)
            })
            #expect(await service.disabled() == expected)
        }
    }

    @Test func groupsRequestsByOwnerAndIgnoresUnrelatedActivity() {
        func assertion(_ name: String, _ type: String, _ level: Int = 255) -> [String: Any] {
            ["Process Name": name, "AssertType": type, "AssertLevel": level]
        }
        let data: [Int32: [[String: Any]]] = [
            40: [assertion("powerd", "PreventUserIdleSystemSleep")],
            41: [assertion("caffeinate", "PreventUserIdleDisplaySleep"),
                 assertion("caffeinate", "PreventUserIdleSystemSleep")],
            42: [assertion("Video Player", "NoIdleSleepAssertion")],
            43: [assertion("Backup", "PreventDiskIdle")],
            44: [assertion("Inactive", "PreventUserIdleSystemSleep", 0)],
            45: [assertion("Other", "NoDisplaySleepAssertion")],
            46: [assertion("WindowServer", "UserIsActive")],
            47: [assertion("Download", "PreventSystemSleep")],
            48: [["AssertType": "PreventUserIdleSystemSleep", "AssertLevel": 255],
                 assertion("FallbackApp", "PreventUserIdleSystemSleep")]
        ]
        let requests = SleepRequest.requests(in: data, excluding: nil).sorted { $0.pid < $1.pid }
        #expect(requests == [
            SleepRequest(pid: 41, processName: "caffeinate", scope: .both),
            SleepRequest(pid: 42, processName: "Video Player", scope: .mac),
            SleepRequest(pid: 45, processName: "Other", scope: .display),
            SleepRequest(pid: 47, processName: "Download", scope: .adapter),
            SleepRequest(pid: 48, processName: "FallbackApp", scope: .mac)
        ])
        #expect(!SleepRequest.requests(in: data, excluding: 41).contains { $0.pid == 41 })
    }

    @Test(arguments: [true, false])
    func noninteractiveSleepChangeAndReadback(disabled: Bool) async throws {
        let value = disabled ? "1" : "0"
        let commands = CommandRecorder()
        let service = SystemSleep { path, args, _ in
            await commands.record([path] + args)
            return path == "/usr/bin/pmset" ? Data("SleepDisabled \(value)".utf8) : Data()
        }
        try await service.setDisabled(disabled)
        #expect(await commands.rows == [
            ["/usr/bin/sudo", "-n", "-k", "/usr/bin/pmset", "-a", "disablesleep", value],
            ["/usr/bin/pmset", "-g"]
        ])
    }

    @Test(arguments: [true, false])
    func missingRuleAsksOnceForOnlyTheRequestedChange(disabled: Bool) async throws {
        let commands = CommandRecorder()
        let value = disabled ? "1" : "0"
        let service = SystemSleep { path, args, _ in
            await commands.record([path] + args)
            switch path {
            case "/usr/bin/sudo": throw CocoaError(.fileWriteNoPermission)
            case "/usr/bin/osascript":
                #expect(args[2] == "/usr/bin/pmset -a disablesleep \(value)")
                #expect(args[1].contains("with administrator privileges"))
                return Data("ok\n".utf8)
            default: return Data("SleepDisabled \(value)".utf8)
            }
        }
        try await service.setDisabled(disabled)
        #expect(await commands.rows.map { $0[0] } == ["/usr/bin/sudo", "/usr/bin/osascript", "/usr/bin/pmset"])
    }

    @Test func cancelledApprovalDoesNotRetry() async {
        let commands = CommandRecorder()
        let service = SystemSleep { path, args, _ in
            await commands.record([path] + args)
            if path == "/usr/bin/sudo" { throw CocoaError(.fileWriteNoPermission) }
            return Data("cancelled\n".utf8)
        }
        await #expect(throws: CancellationError.self) { try await service.setDisabled(true) }
        #expect(await commands.rows.count == 2)
    }

    @Test func failedApprovalIsReported() async {
        let service = SystemSleep { _, _, _ in throw CocoaError(.fileWriteNoPermission) }
        await #expect(throws: LidPermissions.Failure.authorization) { try await service.setDisabled(false) }
    }

    @Test func rejectsUnconfirmedSleepChange() async {
        let unchanged = SystemSleep { _, _, _ in Data("SleepDisabled 0".utf8) }
        await #expect(throws: SystemSleep.ChangeError.notVerified) { try await unchanged.setDisabled(true) }
    }

    @Test func allowSleepNoninteractivelyUsesPasswordlessSudoOnly() async {
        let commands = CommandRecorder()
        let allowed = SystemSleep { path, args, _ in
            await commands.record([path] + args)
            return path == "/usr/bin/pmset" ? Data("SleepDisabled 0".utf8) : Data()
        }
        #expect(await allowed.allowSleepNoninteractively())
        #expect(await commands.rows == [
            ["/usr/bin/sudo", "-n", "-k", "/usr/bin/pmset", "-a", "disablesleep", "0"],
            ["/usr/bin/pmset", "-g"]
        ])

        let enableCommands = CommandRecorder()
        let enabled = SystemSleep { path, args, _ in
            await enableCommands.record([path] + args)
            return path == "/usr/bin/pmset" ? Data("SleepDisabled 1".utf8) : Data()
        }
        #expect(await enabled.setDisabledNoninteractively(true))
        #expect(await enableCommands.rows == [
            ["/usr/bin/sudo", "-n", "-k", "/usr/bin/pmset", "-a", "disablesleep", "1"],
            ["/usr/bin/pmset", "-g"]
        ])

        let deniedCommands = CommandRecorder()
        let denied = SystemSleep { path, args, _ in
            await deniedCommands.record([path] + args)
            throw CocoaError(.fileWriteNoPermission)
        }
        #expect(!(await denied.allowSleepNoninteractively()))
        #expect(await deniedCommands.rows.map { $0[0] } == ["/usr/bin/sudo"])
    }
}

private actor CommandRecorder {
    private(set) var rows: [[String]] = []
    func record(_ command: [String]) { rows.append(command) }
}
