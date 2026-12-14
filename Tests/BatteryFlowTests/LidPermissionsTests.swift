import Foundation
import Testing
@testable import BatteryFlow

struct LidPermissionsTests {
    private let commands = "/usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0"

    @Test func permissionStates() {
        let listing = "    (root) NOPASSWD: \(commands)"
        #expect(LidPermissions.state(ruleExists: false, listing: "") == .standard)
        #expect(LidPermissions.state(ruleExists: false, listing: "(ALL) ALL") == .standard)
        #expect(LidPermissions.state(ruleExists: false, listing: "(nobody) NOPASSWD: \(commands)") == .standard)
        #expect(LidPermissions.state(ruleExists: false, listing: listing) == .external)
        #expect(LidPermissions.state(ruleExists: true, listing: listing) == .managed)
        #expect(LidPermissions.state(ruleExists: true, listing: "") == .unavailable)
        #expect(LidPermissions.state(ruleExists: false, listing: "(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1") == .standard)
    }

    @Test func cancelledSetupDoesNotRequestSleepChanges() async {
        let permission = LidPermissions(uid: 502) { path, args, _ in
            #expect(path == "/usr/bin/osascript")
            #expect(args[2].contains("batteryflow-lid-502"))
            #expect(!args[2].contains("/pmset-sleep"))
            return Data("cancelled".utf8)
        }
        await #expect(throws: CancellationError.self) { try await permission.setPasswordless(true) }
    }

    @Test func installationAndRemovalInIsolatedDirectory() throws {
        let sandbox = try RuleSandbox()
        defer { sandbox.cleanUp() }
        #expect(try sandbox.change(enable: true))
        let expected = "# Managed by Battery Flow (lid sleep v1)\n#502 ALL=(root) NOPASSWD: \(commands)\n"
        #expect(try String(contentsOf: sandbox.rule, encoding: .utf8) == expected)
        #expect(try !sandbox.change(enable: true))
        #expect(try sandbox.change(enable: false))
        #expect(!FileManager.default.fileExists(atPath: sandbox.rule.path))
    }

    @Test func existingRulesAreNeitherOverwrittenNorRemoved() throws {
        let sandbox = try RuleSandbox()
        defer { sandbox.cleanUp() }
        try Data("# unrelated policy\n".utf8).write(to: sandbox.rule)
        #expect(try !sandbox.change(enable: true))
        #expect(try !sandbox.change(enable: false))
        #expect(try String(contentsOf: sandbox.rule, encoding: .utf8) == "# unrelated policy\n")
    }

    @Test func refusesSymlinksEvenToAnIdenticalRule() throws {
        let sandbox = try RuleSandbox()
        defer { sandbox.cleanUp() }
        #expect(try sandbox.change(enable: true))
        let original = sandbox.directory.appendingPathComponent("original")
        try FileManager.default.moveItem(at: sandbox.rule, to: original)
        try FileManager.default.createSymbolicLink(at: sandbox.rule, withDestinationURL: original)
        #expect(try !sandbox.change(enable: false))
        #expect(try !sandbox.change(enable: true))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: sandbox.rule.path) == original.path)
    }

    @Test func failedValidationRestoresPreviousState() throws {
        let sandbox = try RuleSandbox()
        defer { sandbox.cleanUp() }
        #expect(try !sandbox.change(enable: true, failValidation: true))
        #expect(!FileManager.default.fileExists(atPath: sandbox.rule.path))
        #expect(try sandbox.change(enable: true))
        #expect(try !sandbox.change(enable: false, failValidation: true))
        #expect(FileManager.default.fileExists(atPath: sandbox.rule.path))
    }
}

// Run the actual file operations in a temporary working directory. No admin prompts, sudo or
// changes to host policy. visudo -cf parses only the generated candidate file.
private struct RuleSandbox {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var rule: URL { directory.appendingPathComponent("batteryflow-lid-502") }

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    func change(enable: Bool, failValidation: Bool = false) throws -> Bool {
        let validation = failValidation ? "false" : "true"
        let script = LidPermissions(uid: 502).ruleScript(enable: enable)
            .replacingOccurrences(of: "/private/etc/sudoers.d/", with: "./")
            .replacingOccurrences(of: "/usr/sbin/chown root:wheel", with: ":")
            .replacingOccurrences(of: "/usr/sbin/visudo -c\n", with: "true\n")
            .replacingOccurrences(of: "/usr/sbin/visudo -c;", with: "\(validation);")
            .replacingOccurrences(of: "/usr/sbin/visudo -c ||", with: "\(validation) ||")
            .replacingOccurrences(of: "/usr/bin/id -nu 502", with: "/usr/bin/id -un")
            .replacingOccurrences(of: "/usr/bin/sudo -n -l -U \"$account\"", with: "/usr/bin/grep NOPASSWD \"$rule\"")
        guard !script.contains("/etc/"), !script.contains("/usr/bin/sudo"), !script.contains("chown") else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.currentDirectoryURL = directory
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
