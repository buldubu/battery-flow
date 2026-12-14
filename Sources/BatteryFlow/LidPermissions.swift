import Foundation

/// The permission belongs to the account, independent of app preferences and the current sleep setting.
struct LidPermissions: Sendable {
    enum State: Equatable { case standard, managed, external, unavailable }
    enum Failure: LocalizedError {
        case authorization, configuration
        var errorDescription: String? {
            switch self {
            case .authorization: "macOS could not change system sleep. Check administrator access and try again."
            case .configuration: "Could not update sleep permissions. Check administrator access and the existing sudoers configuration."
            }
        }
    }

    let uid: uid_t
    let run: SystemSleep.Command
    private static let pmset = "/usr/bin/pmset -a disablesleep"
    private var rulePath: String { "/private/etc/sudoers.d/batteryflow-lid-\(uid)" }

    init(uid: uid_t = getuid(), run: @escaping SystemSleep.Command = BoundedCommand.run) {
        self.uid = uid
        self.run = run
    }

    func state() async -> State {
        guard uid > 0 else { return .unavailable }
        let exists = Self.regularFileExists(at: rulePath)
        let listing = try? await run("/usr/bin/sudo", ["-n", "-k", "-l"], 3)
        return Self.state(ruleExists: exists, listing: String(decoding: listing ?? Data(), as: UTF8.self))
    }

    private static func regularFileExists(at path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    // The listing is informational only. sudo decides access on each actual request.
    static func state(ruleExists: Bool, listing: String) -> State {
        let commands = listing.split(whereSeparator: \.isNewline).flatMap { line -> [String] in
            guard let prefix = line.range(of: "NOPASSWD:"),
                  ["(root)", "(ALL)", "(ALL : ALL)"].contains(line[..<prefix.lowerBound].trimmingCharacters(in: .whitespaces))
            else { return [] }
            return line[prefix.upperBound...].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        let granted = commands.contains("\(pmset) 0") && commands.contains("\(pmset) 1")
        if ruleExists { return granted ? .managed : .unavailable }
        return granted ? .external : .standard
    }

    func changeSleep(_ disabled: Bool) async throws {
        let action = disabled ? "disable" : "allow"
        try await authorize("\(Self.pmset) \(disabled ? 1 : 0)",
            prompt: "Battery Flow wants to \(action) system sleep on battery and AC power, even after quitting.",
            failure: .authorization)
    }

    func setPasswordless(_ enabled: Bool) async throws {
        guard uid > 0 else { throw Failure.configuration }
        let prompt = enabled
            ? "Allow any app in your account to turn system sleep on or off without a password."
            : "Remove the passwordless sleep permission added by Battery Flow."
        try await authorize(ruleScript(enable: enabled), prompt: prompt, failure: .configuration)
    }

    // All substitutions are fixed strings or the numeric real UID. Never interpolate a username,
    // user preference, path supplied by the caller, or the output of sudo into root shell code.
    func ruleScript(enable: Bool) -> String {
        let prepare = """
        set -eu
        umask 077
        rule=\(rulePath)
        /usr/sbin/visudo -c
        stage=$(/usr/bin/mktemp -d /private/etc/sudoers.d/.batteryflow.XXXXXXXX)
        trap '[ ! -e "$rule" ] && [ -f "$stage/previous" ] && /bin/mv "$stage/previous" "$rule" || true; /bin/rm -f "$stage/expected" "$stage/previous"; /bin/rmdir "$stage" 2>/dev/null || true' EXIT
        /usr/bin/printf '%s\\n' '# Managed by Battery Flow (lid sleep v1)' \
          '#\(uid) ALL=(root) NOPASSWD: \(Self.pmset) 1, \(Self.pmset) 0' > "$stage/expected"
        /usr/sbin/chown root:wheel "$stage/expected"
        /bin/chmod 0440 "$stage/expected"
        /usr/sbin/visudo -cf "$stage/expected"

        """
        if enable {
            return prepare + """
            [ ! -e "$rule" ] && [ ! -L "$rule" ] || exit 1
            account="$(/usr/bin/id -nu \(uid))"
            /bin/ln "$stage/expected" "$rule"
            if ! /usr/sbin/visudo -c || ! /usr/bin/sudo -n -l -U "$account" | /usr/bin/grep -Fq 'NOPASSWD: \(Self.pmset) 1, \(Self.pmset) 0'; then
                [ "$rule" -ef "$stage/expected" ] && /bin/rm "$rule"
                exit 1
            fi
            """
        }
        return prepare + """
        [ -f "$rule" ] && [ ! -L "$rule" ] || exit 1
        /usr/bin/cmp -s "$stage/expected" "$rule"
        /bin/mv "$rule" "$stage/previous"
        if ! /usr/sbin/visudo -c; then
            /bin/mv "$stage/previous" "$rule"
            exit 1
        fi
        /bin/rm "$stage/previous"
        """
    }

    private func authorize(_ command: String, prompt: String, failure: Failure) async throws {
        let script = """
        on run argv
            try
                do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges
                return "ok"
            on error number -128
                return "cancelled"
            end try
        end run
        """
        let result: Data
        do { result = try await run("/usr/bin/osascript", ["-e", script, command, prompt], 120) }
        catch is CancellationError { throw CancellationError() }
        catch { throw failure }
        switch String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) {
        case "ok": return
        case "cancelled": throw CancellationError()
        default: throw failure
        }
    }
}
