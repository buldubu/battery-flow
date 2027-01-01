# Changelog

Versions 0.3.0–0.3.3 were distributed as local builds.

## 0.5.1 — 2027-01-01

### Added

- Automatically restore Keep Awake sessions (preserving remaining time on unexpired timed sessions) and passwordless closed-lid sleep override once plugged into power and charged above the low-battery safety guard threshold.

## 0.5.0 — 2026-12-31

### Added

- A separate menu-bar cup starts and stops a temporary Keep Awake session with one click. Right-click to choose timed sessions (30 minutes to 4 hours), choose whether to keep the display on, see sleep requests from other apps, or control the persistent sleep override for closed-lid use.
- The lid control requests macOS approval by default. Keep Awake settings include optional passwordless access for the two sleep commands.
- **Dim Display on Lid Close** in the cup menu and Keep Awake settings lowers the built-in display to 0% brightness on close and restores the previous level on open, with an optional mode to dim only when lid sleep is disabled.
- **Low-battery safety guard** automatically stops active Keep Awake sessions at a configurable battery threshold (15% by default) and re-enables lid sleep without prompting when Passwordless Lid Control is active.
- **Thermal pressure monitoring** via `ProcessInfo.thermalState` shows high/critical thermal warnings in the power panel and Keep Awake menu.
- Configurable **menu bar display modes**: Icon Only, Percentage, Power (W), Time Remaining, or Percentage & Power.
- **Native macOS notifications** (with hysteresis and cooldowns) for low battery, charge target reached, sustained high power draw, thermal pressure warnings, and low-battery sleep guard actions.
- Contiguous time-integrated energy totals (Wh used, plus battery charged/discharged Wh in the tooltip) in the History summary, skipping sleep gaps.
- Show charging time remaining while charging—automatically using macOS’s active charge limit while plugged in (via `powerd`’s readable charging policy without `sudo`) or macOS’s time-to-full estimate otherwise, and display the active charge limit when paused or in Battery Settings.

### Changed

- Reorganize Settings into four tabs: General, Keep Awake, History, and Battery.
- Replace Temperature with Remaining, showing estimated remaining energy, capacity at full charge, and runtime at the current discharge rate.
- Remove the temperature chart and unit picker. Older readings remain available in CSV exports.
- Move the raw battery percentage to the charge indicator tooltip.
- Keep the latest local rollback backup and move older installer backups to the Trash after a successful update.

### Fixed

- Close a concurrency race in `BoundedCommand` between task cancellation and continuation attachment by synchronizing `continuation` and launch state under one lock.
- Wait briefly on lid open in `LidBrightness` before restoring brightness so `corebrightnessd` wakes the ambient light sensor and avoids committing a 0-lux Auto-Brightness curve shift; preserve manual brightness adjustments made before restore completes.
- Prevent false 2-minute history chart gaps during hidden Low Power Mode polling when a 60-second poll lands just under the 60-second recording threshold.
- Avoid falling back to macOS’s 100% time-to-full estimate when charging at or below an active charge limit without live battery watts.
- Refresh the Keep Awake lid-sleep badge automatically on wake and power-management configuration changes (`pmset` updates outside Battery Flow).
- Clear unpinned hover selections cleanly when the pointer leaves the history chart while keeping keyboard and click/drag selections pinned.
- Preserve continuous series and the 600-point bucketing limit for partial power telemetry, render isolated single-sample chart segments with points, and include dates on cross-midnight bucket spans.
- Reset presentation caching and smoothing across sleep/wake cycles and telemetry read failures, clear stale transition flags, and omit power timestamps when all power channels are unavailable.
- Observe `AppleSmartBattery` interest notifications directly so settled connected hidden polling returns to 30/60 seconds, and unregister `PowerEvents` observers safely on `deinit`.
- Run `BoundedCommand` off Swift's cooperative thread pool with `terminationHandler` (avoiding cross-thread `waitUntilExit` deadlocks), full `Task` cancellation support, and a dedicated error type.
- Keep CSV export state alive across popover dismissal by hoisting `HistoryExportController` onto `AppModel`.
- Avoid background `sudo -l` checks while Settings is closed, verify regular non-symlink rule files and active grants for lid permissions, and harden removal cleanup.
- Deduplicate history recovery backups across repeated write failures, eliminate sub-second recording drift gaps and backward clock stalls, and track history mutations by data revision instead of scanning on the main actor.
- Render menu-bar icons with `NSImage(size:flipped:drawingHandler:)` for dynamic Retina scaling, size popovers for the active screen, add a VoiceOver menu action and lid-sleep badge to Keep Awake, and fix multi-user installer process scoping and `soak-test.py` process matching.

## 0.4.1 — 2026-11-01

### Changed

- Plot history as signed power flow: adapter supply above zero, Mac consumption below zero, battery charging below zero, and battery discharge above zero.
- Explain the chart signs in the legend and show explicit Charging, Discharging, and Idle battery readouts during inspection.
- Preserve recorded history, CSV signs, and consumption statistics; the sign conversion applies only to chart presentation.

## 0.4.0 — 2026-11-01

### Added

- Inspect history with a pointer, drag gesture, arrow keys, or previous/next controls. Readouts identify averaged chart buckets and their recorded time spans.
- Show average and peak measurements calculated from original observations in the selected range.
- Export original observations for the selected range to CSV, including UTC timestamps, Celsius temperatures, quality, and reading provenance. Missing and rejected values stay blank.

### Fixed

- Expire cached wattages after 45 seconds, preserving current charge and charging status while displaying a clear waiting message. Prolonged unsettled telemetry returns to normal polling intervals.
- Use a shared SwiftPM entry point for builds, tests, packaging, and UI review. Probe SwiftUI SDK compatibility, select a working older installed SDK when necessary, and respect explicit SDK/backend overrides.
- Resolve packaged executable locations through SwiftPM rather than assuming a build-system-specific output path.
- Present the isolated UI-review window on launch by declaring its window scene before its menu-bar scene.

## 0.3.7 — 2026-09-11

### Changed

- Slim the charging battery outline and bolt, and reduce the plug artwork to better match macOS menu-bar icons.

## 0.3.6 — 2026-09-11

### Fixed

- Keep cached wattages pending when sample counters are unchanged; ignore changes to unused voltage/current inputs.
- Respect macOS reporting that charging stopped, excluding conflicting positive battery power from live animation and history.
- Show a neutral plug for up to three seconds on a new power connection, ending immediately when charging or a full battery is reported.

## 0.3.5 — 2026-09-09

### Fixed

- Refresh promptly after adapter and charging-status changes, including charge-limit changes that do not disconnect the cable.
- Keep retrying while macOS power telemetry settles so hidden status no longer waits for the normal 30-second polling interval.
- Treat macOS charging status as authoritative when older wattage samples disagree, and exclude those samples from animation and history.
- Accept fresh battery and system-load samples while adapter input remains idle, preventing connected non-charging telemetry from remaining blank.
- Keep the last coherent same-source wattages visible during a transition without presenting them as current measurements.
- Distinguish connected battery discharge from a disconnected Mac while retaining Adapter + Battery when the adapter also supplies power.

### Changed

- Update the soak validator for legitimate battery discharge during a connected, non-charging state.

## 0.3.4 — 2026-09-08

### Fixed

- Show only the sailboat during Sailing, with the optional percentage when enabled.
- Draw the actual charge level behind a centered lightning bolt while charging, without extra menu-bar width.
- Render each menu-bar state as a single native image so its symbols and optional percentage remain visible.
- Prevent delayed battery-only power readings from overriding macOS's charging status; suppress conflicting wattages and animation until readings agree.
- Reset the menu-bar indicator when telemetry becomes stale.

### Added

- Regression tests for charging transitions, proportional battery fill, and Sailing rendering.
- A native menu-bar item in the isolated UI review app.
- MIT licensing, contributor documentation, repository hygiene checks, and staged pre-commit checks.
- Build and test CI plus tag-triggered releases with version, ancestry, signing, and package validation.
- License and platform notices in packaged applications.

## 0.3.1 — 2026-09-07

### Changed

- Use consistent interface labels, supporting text, and live-reading typography across the panel, charts, and Settings.
- Improve wrapping and spacing for long messages and health conditions.
- Animate power-flow strokes with Core Animation to reduce application CPU use.

### Fixed

- Replace a health-warning symbol that did not render.
- Restore the sailboat beside the charge-level menu-bar battery for Not Charging.

## 0.3.0 — 2026-09-06

### Added

- Native General, History, and Battery Settings with persisted preferences.
- OS-reported battery health, dated cached values, and manual health refresh.
- Optional telemetry with provenance, power-balance validation, and explicit power states.
- Serialized JSONL persistence, versioned records, recovery backups, save retries, and retention controls.
- Adaptive polling, presentation-only smoothing, and a SwiftPM test target.

### Changed

- Rename Native Sailing to Not Charging and distinguish Fully Charged.
- Keep adapter rating separate from actual input power.
- Preserve legacy measurements and exclude inconsistent legacy power from graphs.
- Use stable aggregation, linear chart interpolation, and visible recording gaps.
