#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
SOURCE="$ROOT/build/BatteryFlow.app"
DESTINATION="/Applications/BatteryFlow.app"
HISTORY_FILE="$HOME/Library/Application Support/BatteryFlow/power-history.jsonl"

"$ROOT/Scripts/package-app.sh"
codesign --verify --deep --strict "$SOURCE"
# Snapshot the candidates before creating this install's backup. Never follow links.
previous_rollbacks=("$ROOT"/build/rollback-*(N/))
ROLLBACK_DIR="$(mktemp -d "$ROOT/build/rollback-$(date +%Y%m%d-%H%M%S)-XXXXXX")"
if [[ -d "$DESTINATION" ]]; then ditto "$DESTINATION" "$ROLLBACK_DIR/BatteryFlow.app"; fi

# Resume only a session owned by the copy we're updating. Normal launches stay off.
launch_args=()
for app_pid in $(pgrep -x -u "$(id -u)" BatteryFlow || true); do
    if [[ "$(ps -p "$app_pid" -o command=)" == "$DESTINATION/Contents/MacOS/BatteryFlow"* ]] &&
        pgrep -P "$app_pid" -fx "/usr/bin/caffeinate -d?i -w $app_pid" >/dev/null; then
        launch_args=(--args --keep-awake)
    fi
done

# Stop the old writer before taking the history snapshot.
pkill -x -u "$(id -u)" BatteryFlow 2>/dev/null || true
for attempt in {1..50}; do
    pgrep -x -u "$(id -u)" BatteryFlow >/dev/null || break
    sleep 0.1
done
if pgrep -x -u "$(id -u)" BatteryFlow >/dev/null; then
    echo "Battery Flow did not exit; installation stopped before replacing it." >&2
    exit 1
fi
if [[ -f "$HISTORY_FILE" ]]; then cp "$HISTORY_FILE" "$ROLLBACK_DIR/power-history.jsonl"; fi
defaults export local.buldubu.BatteryFlow "$ROLLBACK_DIR/preferences.plist" 2>/dev/null || true

rm -rf "$DESTINATION"
if ! ditto "$SOURCE" "$DESTINATION" || ! codesign --verify --deep --strict "$DESTINATION"; then
    rm -rf "$DESTINATION"
    if [[ -d "$ROLLBACK_DIR/BatteryFlow.app" ]]; then
        ditto "$ROLLBACK_DIR/BatteryFlow.app" "$DESTINATION"
        open "$DESTINATION" "${launch_args[@]}"
    fi
    echo "Installation failed; the previous application was restored." >&2
    exit 1
fi
open "$DESTINATION" "${launch_args[@]}"
echo "Installed: $DESTINATION"
echo "Rollback backup: $ROLLBACK_DIR"

# Only retire known installer backups after a successful update. A fresh install
# without a previous app must not displace the last recoverable copy.
[[ -d "$ROLLBACK_DIR/BatteryFlow.app" ]] || exit 0
move_to_trash() {
    if [[ -x /usr/bin/trash ]]; then
        /usr/bin/trash -s "$1"
    else
        # macOS 13 and 14 predate the trash command.
        /usr/bin/swift -e 'import Foundation
            try FileManager.default.trashItem(at: URL(fileURLWithPath: CommandLine.arguments[1]), resultingItemURL: nil)' "$1"
    fi
}
for backup in "${previous_rollbacks[@]}"; do
    [[ "${backup:t}" =~ '^rollback-[0-9]{8}-[0-9]{6}-[[:alnum:]]{6}$' ]] || continue
    [[ -d "$backup" && ! -L "$backup" ]] || continue
    entries=("$backup"/*(DN:t))
    for entry in "${entries[@]}"; do
        case "$entry" in
            BatteryFlow.app|power-history.jsonl|preferences.plist|.DS_Store) ;;
            *) continue 2 ;;
        esac
    done
    move_to_trash "$backup" || echo "Could not move old backup to Trash: $backup" >&2
done
