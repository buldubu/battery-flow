# Architecture

Battery Flow is a SwiftPM executable with SwiftUI views and AppKit window integration. It has no external package dependencies.

## Telemetry

`BatteryTelemetryReader` reads AppleSmartBattery properties through IOKit and power-source state through the macOS power-source API. `PowerMath` validates individual values and power balance, retaining legitimate zeros and rejecting invalid ranges and sentinels.

Each power reading has reported, calculated, or unavailable provenance. Adapter rating is separate from actual input. Direct telemetry takes priority; voltage/current calculations and balanced-power derivations require sufficient valid measurements. A disagreement greater than 1 W suppresses misleading power values while retaining valid charge, energy, and health information.

Remaining and full energy are live estimates. The reader accepts a matched pair of remaining and full charge values (mAh) from the root or nested BatteryData dictionary. It multiplies each by nominal pack voltage (mV) and divides by 1,000,000 for Wh. When nominal voltage is missing, the M1 MacBook Air with a 4,382 mAh design capacity uses 11.39 V based on [Apple’s 49.9 Wh rating](https://support.apple.com/en-us/111883). Other packs fall back to live voltage, so both estimates may vary with charge. Missing or implausible inputs leave energy unavailable.

The runtime estimate divides remaining Wh by the magnitude of the displayed battery discharge in watts. It requires fresh battery-only power above the idle threshold. While charging, Battery Flow shows macOS’s reported `Time to Full Charge` (falling back to `AvgTimeToFull` when absent). While connected to AC power, it also reads macOS `powerd`’s world-readable `/Library/Preferences/com.apple.powerd.charging.plist` via `PropertyListSerialization` (verifying `bootSessionUUID` without unarchiving private classes) to detect an active sub-100% charge limit without privileges; when below that limit, it estimates time to the limit from the current charge rate (bounded by macOS’s time-to-full). Energy and time estimates stay out of the history file. The old temperature field is retained for reading and exporting legacy observations.

`PowerMonitor` coordinates one cancellable polling schedule, coalesces source notifications, observes `ProcessInfo.thermalStateDidChangeNotification`, and prevents overlapping reads. Intervals are 1 second visible and 30 seconds hidden, or 2/60 seconds in Low Power Mode (with a brief catch-up poll when a hidden 60-second wake lands just under the 60-second history interval). Opening the panel, waking, and changing power source trigger a refresh.

Live presentation uses a three-second time-based smoothing constant. Source, state, direction, and sleep/wake changes reset smoothing. History receives validated unsmoothed observations. Failures preserve the last successful timestamp and mark readings stale.

Unsettled or inconsistent wattages can reuse a coherent same-connection presentation only while its power timestamp is less than 45 seconds old. At the boundary, cached watts are removed and a waiting message appears, without invalidating independently fresh charge/status readings. An uninterrupted wait longer than 45 seconds returns hidden polling to 30/60 seconds; a new source/status transition or wake starts a fresh retry window.

Some IORegistry telemetry keys and `system_profiler` output are hardware- and OS-dependent. Missing values remain unavailable; compatibility with every future schema is not assumed.

## Health

Health is independent of live power. The fast power-source API supplies condition; a bounded background `system_profiler SPPowerDataType -json` read supplies detailed OS health and maximum capacity. It runs at startup, at most hourly, or on manual refresh, with a ten-second timeout.

Successful values are cached with their dates. An OS service warning is retained if the fast API temporarily reports Good. The app does not derive a service diagnosis from capacity or cycle thresholds.

## Persistence

`HistoryPersistence` is a serial actor. Load, append, prune, retry, and clear transactions contain no suspension points. `HistoryStore` publishes UI state on the main actor.

History records one observation per minute while awake and recording. JSONL schema 2 adds quality and provenance. Legacy records, including the old sailing state, retain timestamps and measurements. Invalid legacy power is excluded from power graphs and counted.

Recovery backs up partially damaged files before rewriting valid records. Wholly unreadable or future-format files remain untouched. Pending writes stay in memory within retention; retries reconcile IDs to avoid duplicate records after partial writes. Quitting before a failed save is recovered can lose pending observations.

Aggregation is cached by data revision, range, and current minute. Stable time buckets and separate recording segments preserve graph identity and visible gaps. Charts use linear interpolation.

Chart inspection snaps to plotted samples and reports the original observation count and time span for each bucket. Summary statistics use unaggregated valid observations, and energy totals integrate contiguous valid intervals (`< 120 s`) while skipping sleep gaps. CSV export snapshots the selected range, including pending observations, before opening a standalone save panel. Encoding and atomic disk writes run off the main actor; the export controller remains alive until completion or cancellation even if the popover closes. CSV includes quality/provenance and leaves rejected power values blank.

`HistoryPowerFlow` converts only plotted values to a source/consumer convention: adapter input stays positive, Mac consumption is negated, and battery power is negated so charging is below zero and discharge above zero. Inspection uses directional battery labels. Aggregation, summary statistics, history files, and CSV keep the original measurement convention.

## Build tooling

`Scripts/swift-tool.py` is shared by the Makefile, test runner, packager, and UI-review builder. It uses the native SwiftPM backend by default and probes SwiftUI `@State` at the app's deployment target before selecting an SDK. Only automatic SDK selection may fall back to an older installed SDK. SDK and backend overrides are supported; packagers query SwiftPM for executable locations. The selected toolchain remains controlled by `DEVELOPER_DIR`/`xcode-select`.

## UI and preferences

`AppPreferences` stores typed preferences in UserDefaults. `SettingsWindowController` reuses one NSWindowController hosting SwiftUI content. `LaunchAtLoginController` treats macOS registration status as authoritative and only changes registration in response to user action.

`AppTypography` defines shared text roles. `PowerFlowLines` uses Core Animation for moving dashes; SwiftUI updates the layout and values with readings. Hidden views, disabled animation, Reduce Motion, Low Power Mode, and stale readings pause motion.

The reader, clock, preferences, health service, and history file access can be injected. Tests and the UI review tool use isolated stores rather than changing an installed application's data.

## Sleep controls and alerts

`LidBrightness` watches `IOPMrootDomain` clamshell notifications independently of sleep assertions (or gated to `SleepDisabled == 1` when configured). It rechecks the lid after wake and display changes, pauses briefly on lid open so `corebrightnessd` wakes the ambient light sensor before restoring brightness, preserves manual brightness adjustments, and retries briefly if the built-in panel is offline. Brightness control uses the private macOS DisplayServices framework, loaded at runtime so the app can still launch if the API goes away. Only a successful dim saves a level in preferences. On relaunch, recovery preserves any nonzero brightness the user has already set.

The cup runs an app-owned `caffeinate` process with a PID lifetime tied to Battery Flow and supports optional timed sessions (`AwakeDuration`). The separate lid control reads `SleepDisabled` from `pmset -g`, refreshes on wake and `com.apple.system.powermanagement.powermanagementconfig` notifications, writes the requested boolean, and verifies it by reading the setting again. It affects the whole system. The menu also reads other processes' active assertions through IOKit.

`BatteryAlertCoordinator` evaluates snapshots and thermal pressure with hysteresis and cooldowns to enforce the low-battery safety guard (pausing `caffeinate`, calling passwordless `pmset -a disablesleep 0` without prompting, and automatically restoring paused sessions and closed-lid sleep override once plugged in above the threshold) and deliver optional native `UNUserNotificationCenter` notifications when running from a bundled `.app`.

The lid action tries `/usr/bin/sudo -n -k /usr/bin/pmset -a disablesleep` with the value `1` or `0`. This ignores cached credentials. If the command fails, macOS requests administrator approval for that change alone. Canceling ends the request. The temporary cup action never requires privileges.

**Passwordless Lid Control** installs a dedicated root-owned 0440 sudoers file at `/private/etc/sudoers.d/batteryflow-lid-<uid>` after explicit confirmation and administrator approval. The account is identified by numeric UID. Remove this rule before deleting or reassigning the account. The installer validates the candidate and full configuration with `visudo`, checks the resulting command list and rolls back failed validation. Removal checks the full contents, including the ownership comment, and refuses symlinks and modified files. The settings UI recognizes explicit external grants for both commands and leaves those grants under external management. The app never edits the main sudoers file.
