# Battery Flow

A macOS menu-bar app for seeing how power moves between your adapter, battery, and Mac.

Battery Flow displays live power, charge, remaining energy, battery health, and local history. A separate cup in the menu bar controls sleep. Charging limits remain under macOS control.

## Features

- Live power flow with charging, fully charged, paused, battery-only, and adapter-plus-battery states.
- Battery condition, maximum capacity, cycles, and the dates of health readings reported by macOS.
- **Remaining** shows estimated energy in watt-hours (Wh) alongside the capacity at full charge. On battery power, the time estimate assumes the current load stays constant. While charging, it shows macOS’s time until full charge, or an estimate to an active macOS charge limit while connected to power.
- Interactive power and charge history with 1-, 7-, or 30-day retention, recorded averages/peaks, contiguous Wh energy totals, and CSV export.
- Configurable menu-bar display: icon only, percentage, live watts, time remaining, or percentage and power.
- Native Settings for appearance, menu-bar readout, Keep Awake & lid dimming, low-battery sleep guard, notifications, history, and launch at login.
- Thermal pressure warnings (`ProcessInfo.thermalState`) in the power panel, Keep Awake menu, and optional notifications.
- Validated readings, visible stale-data warnings, and recovery for partially damaged history files.
- Local operation without accounts, analytics, or network telemetry.

The **Battery** reading in watts (W) shows the rate of energy transfer. For example, 17.9 Wh remaining at a steady draw of 13.5 W gives about 1 hour and 20 minutes. The discharge estimate changes with workload and switches while charging to macOS’s time-to-full estimate (or an estimate to an active macOS charge limit when connected to power), disappearing when waiting for fresh readings. Energy uses the battery gauge’s reported capacities, which can differ from the percentage macOS displays. Hover over the percentage to see the gauge reading.

A neutral plug appears for up to three seconds after connecting power while charging status settles. It switches immediately when macOS reports charging or a full battery.

During a telemetry transition, last-known wattages remain visible for at most 45 seconds after their last coherent reading. A waiting label distinguishes cached values from live readings. After expiry, wattages are hidden until consistent telemetry returns; charge and charging status continue updating independently.

The lightning bolt inside the battery icon means **Charging**. During **Sailing**, only the sailboat is shown (plus the percentage when enabled): an adapter is connected and charging is paused. The battery icon reflects the current charge level, including a proportional fill behind the lightning bolt while charging.

## Keep Awake

Click the cup to start or stop a temporary `caffeinate` session. A filled cup means Battery Flow has an active session. Click the battery to open the usual power panel. macOS positions the two icons independently.

Right-click or Control-click the cup for sleep options.

- **Keep Mac Awake** starts or stops the temporary session. Ordinary launches start with it off. The installer resumes an active session when updating the app.
- **Keep Awake For** starts or updates a timed session (Indefinitely, 30 minutes, 1 hour, 2 hours, or 4 hours) with remaining time shown in the menu and tooltip.
- **Keep Display On** also prevents display sleep during a session. This preference is on by default. Changes apply immediately. Uncheck it to let the display turn off normally.
- **Keep Awake with Lid Closed** toggles the system-wide sleep override on battery and AC power. A checkmark means sleep is disabled, including while the lid is open and after quitting. The cup badge also refreshes automatically on wake and external `pmset` changes. Select it again to allow sleep. This undocumented setting can vary by Mac and macOS release. Turn it off before putting the Mac in a bag.
- **Dim Display on Lid Close** sets the built-in display to 0% brightness when you close the lid and restores its previous brightness after a short ambient-light settle window when you reopen it. It starts on by default and can optionally be limited in Settings to apply only when lid sleep is disabled. Manual brightness adjustments made before restore completes are preserved. External displays and sleep settings stay unchanged. Turn it off or quit Battery Flow to restore brightness early.
- **Low-battery safety guard** (configurable in **Settings → Keep Awake**, 15% by default) automatically pauses active Keep Awake sessions on battery power, re-enables lid sleep without prompting when Passwordless Lid Control is active, and automatically restores them once plugged into power above the threshold (unless you changed them manually in the meantime).
- **Apps Preventing Sleep** lists other processes requesting wakefulness when you open the menu. A detached session with no identifiable app appears as **Other Session**.

Stopping a session or quitting releases only Battery Flow's own wake request. Other apps and the system-wide setting can keep your Mac awake even with an empty cup.

### Sleep permissions

Only **Keep Awake with Lid Closed** needs administrator access. By default, macOS asks for approval each time you change it. Canceling leaves the setting unchanged. Battery Flow never stores a password or installs a background service.

**Passwordless Lid Control** is optional and off by default. In **Settings → Keep Awake → Permissions**, turn it on and approve the change once. This grants **any process running under your account** permission to enable or disable system sleep. The permission covers only `/usr/bin/pmset -a disablesleep 1` and `/usr/bin/pmset -a disablesleep 0`. It persists across app updates and deletion.

To revoke the permission, turn the switch off before uninstalling. Revoking it leaves your current sleep setting unchanged. If you also want to restore normal sleep, uncheck **Keep Awake with Lid Closed** first. Existing rules created outside Battery Flow are honored and left untouched.

## Requirements

- Apple silicon MacBook running macOS 13 or later.
- Swift 6 or later, supplied by Xcode or Apple's Command Line Tools, to build.
- macOS 14 or later to run the Swift Testing suite with the current toolchain.

There are no external Swift package dependencies. Telemetry availability varies by Mac and macOS version; Intel Macs are not currently supported.

The standard commands use `Scripts/swift-tool.py` and Python 3. They explicitly select SwiftPM's native build backend and compile a small SwiftUI probe against the selected SDK. If the default SDK fails the probe, the newest working older installed macOS SDK is selected with a diagnostic. This handles Command Line Tools installations whose macOS 27 SDK lacks the required SwiftUI macro implementation; macOS 26.5 is verified locally. Explicit SDK selections are never silently replaced. If no SDK passes, install matching Xcode/Command Line Tools.

To select an SDK or try another backend, set `BATTERYFLOW_SWIFT_SDK` to its SDK directory and/or `BATTERYFLOW_BUILD_SYSTEM` to `swiftbuild`. `DEVELOPER_DIR` selects the toolchain; an explicit `--sdk` argument also pins the SDK. `SDKROOT` supplies the initial automatic SDK candidate and may fall back if its probe fails. Build, test, package, and UI-review commands use the same selection process.

## Build and install

From the project directory:

```sh
make build
make test
make app
```

The packaged application is created at `build/BatteryFlow.app`. To install and launch it:

```sh
make install
```

Installation saves the previous application, history, and preferences in a local rollback directory before replacing `/Applications/BatteryFlow.app`. After a successful update and launch, the installer keeps the latest backup and moves older installer backups to the Trash. A failed update leaves earlier backups in place. Installation does not register or re-enable launch at login. Local builds use ad-hoc signing; Developer ID signing and notarization are a separate distribution step.

## Settings

Open the menu-bar panel and choose **Settings…**, or press **Command-comma** while Battery Flow has focus. Reopening the app also opens its reusable Settings window.

| Tab | Available settings |
|---|---|
| General | Launch at login, System/Light/Dark appearance, menu-bar readout, flow animation, version/build |
| Keep Awake | Keep display on, lid display dimming (and lid-sleep-only mode), low-battery safety guard, optional passwordless lid control |
| History | Recording, retention, sample counts, retrying failed saves, clearing history |
| Battery | Health and freshness, Refresh Health, Open Battery Settings, battery/power/thermal notifications |

Defaults are System appearance, icon only, animation enabled, recording enabled, 30-day retention, and Power/24H history. Existing macOS login registration is preserved; new installations do not enable it automatically.

Pausing history recording keeps existing data within the retention period. Clearing history and shortening retention enough to delete records require confirmation. Charge limits, Optimized Battery Charging, and Low Power Mode are managed in **macOS Battery Settings**, where available.

## Data and privacy

Expand **History** to inspect readings by hovering or dragging across the chart. Focus the chart and use Left/Right, or choose the previous/next buttons. Hovering clears when the pointer leaves; click/drag and keyboard selections stay pinned until Escape. Averaged chart points show their observation count and time span. Average and peak statistics use valid original observations, rather than averaged chart buckets; energy totals integrate only contiguous valid intervals and skip recording gaps. Gaps remain visible.

The power chart uses positive values for power being supplied and negative values for consumption. Adapter input is above zero; Mac consumption is below zero. Battery charging appears below zero and discharge above zero, with explicit Charging, Discharging, or Idle inspection labels. This separates adapter input from Mac consumption when their wattages match.

**Export CSV…** saves all original observations in the selected time range, across all metrics, including pending unsaved observations. It captures a snapshot when clicked, and the save dialog remains available if the menu-bar popover closes. CSV timestamps use ISO 8601 UTC and numeric fields use decimal points. The temperature column preserves older readings in Celsius and stays blank for new observations. Missing or rejected measurements are blank; quality and provenance columns remain available. Exported files may reveal usage patterns.

CSV retains the recorded measurement convention: adapter input and Mac consumption are positive magnitudes; battery power is positive while charging and negative while discharging. The chart's sign conversion does not change stored or exported readings.

History is stored at `~/Library/Application Support/BatteryFlow/power-history.jsonl`. Preferences and dated health values use the app's local defaults domain. The app does not persist battery serial numbers or change charging hardware settings.

Corrupt-file recovery creates a separate backup before rewriting valid records. Failed saves remain in memory for retry; quitting before they are saved can lose those pending observations. Local diagnostic logs and rollback copies may contain paths and usage history, so review and redact them before sharing an issue report.

## Development

- [Contributing](CONTRIBUTING.md): development workflow, tests, and useful bug reports.
- [Architecture](docs/ARCHITECTURE.md): telemetry, health, scheduling, persistence, and rendering.
- [Changelog](CHANGELOG.md): version history.
- [Platform dependencies and notices](THIRD_PARTY_NOTICES.md).

## Compatibility

Local testing has covered an Apple silicon MacBook Air on macOS 26.6.2. macOS 13 is the minimum deployment target; physical testing on older supported versions and additional hardware remains incomplete. A full VoiceOver and keyboard-only review, native popover lifecycle checks, and real Low Power Mode, Reduce Motion, and login-approval transitions remain unverified.

## License

[MIT](LICENSE). Copyright (c) 2026 Kadir Burak Buldu.
