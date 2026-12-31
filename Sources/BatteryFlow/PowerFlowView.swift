import AppKit
import SwiftUI

struct PowerFlowView: View {
    @ObservedObject var monitor: PowerMonitor
    @ObservedObject var preferences: AppPreferences
    @ObservedObject var history: HistoryStore
    @ObservedObject var exporter: HistoryExportController
    var openSettings: () -> Void
    @State private var historyExpanded = false
    @State private var panelVisible = false
    @State private var screenHeight: CGFloat = 850
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var availableHeight: CGFloat { max(400, screenHeight - 55) }

    private static func activeScreenHeight() -> CGFloat {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        return screen?.visibleFrame.height ?? 850
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if monitor.snapshot.isAwaitingPowerData && monitor.snapshot.errorMessage == nil {
                    Text("Waiting for fresh power readings. Showing the last known wattages briefly.")
                        .font(AppTypography.secondary).foregroundStyle(.secondary)
                }
                if monitor.thermalLevel.isElevated {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(monitor.thermalLevel.title).font(AppTypography.section)
                            Text(monitor.thermalLevel.detail).font(AppTypography.secondary)
                        }
                    } icon: {
                        Image(systemName: "thermometer.high")
                    }
                    .foregroundStyle(monitor.thermalLevel == .critical ? Color.red : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
                }
                PowerFlowDiagram(snapshot: monitor.snapshot,
                    isAnimating: panelVisible && preferences.animationsEnabled && !monitor.isLowPowerMode && monitor.snapshot.canAnimate)
                    .frame(height: 212)
                metrics
                healthRow
                Divider()
                Button {
                    if reduceMotion { historyExpanded.toggle() }
                    else { withAnimation(.easeInOut(duration: 0.2)) { historyExpanded.toggle() } }
                } label: {
                    HStack {
                        Label("History", systemImage: "chart.xyaxis.line").font(AppTypography.section)
                        Spacer()
                        Text(preferences.recordingEnabled ? "\(preferences.retentionDays) \(preferences.retentionDays == 1 ? "day" : "days")" : "Paused")
                            .font(AppTypography.secondary).foregroundStyle(.secondary)
                        Image(systemName: historyExpanded ? "chevron.up" : "chevron.down")
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(historyExpanded ? "Expanded" : "Collapsed")
                if historyExpanded {
                    HistoryChartView(store: history, preferences: preferences, exporter: exporter)
                }
                if let error = monitor.snapshot.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(AppTypography.secondary).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if let error = history.errorMessage {
                    HStack(alignment: .top) {
                        Label("History not saved: \(error)", systemImage: "exclamationmark.triangle")
                            .font(AppTypography.secondary).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        Button("Retry") { Task { await history.retry() } }
                    }
                }
                if let warning = history.recoveryWarning {
                    Text(warning).font(AppTypography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                footer
                Divider()
                HStack {
                    Button("Settings…", action: openSettings)
                        .keyboardShortcut(",", modifiers: .command)
                    Spacer()
                    Text("Charging is managed by macOS").font(AppTypography.secondary).foregroundStyle(.secondary)
                    Button("Quit") { monitor.stop(); NSApplication.shared.terminate(nil) }
                }
                .buttonStyle(.borderless)
            }
            .padding(16)
        }
        .frame(width: 520, height: min(historyExpanded ? 810 : 580, availableHeight))
        .font(AppTypography.body)
        .preferredColorScheme(preferences.appearance.colorScheme)
        .onAppear {
            screenHeight = Self.activeScreenHeight()
            panelVisible = true
            monitor.setPanelVisible(true)
        }
        .onDisappear { panelVisible = false; monitor.setPanelVisible(false); historyExpanded = false }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Label(monitor.snapshot.displayTitle, systemImage: monitor.snapshot.state == .onBattery
                      ? monitor.snapshot.batteryIcon : monitor.snapshot.displayIcon).font(AppTypography.section)
                Spacer()
                Text(monitor.snapshot.chargeText).font(AppTypography.reading)
                    .foregroundStyle(monitor.snapshot.isStale ? .secondary : .primary)
                    .help(monitor.snapshot.hardwarePercent.map {
                        String(format: "Battery gauge: %.1f%%. macOS may adjust the displayed charge.", $0)
                    } ?? "Charge reported by macOS")
            }
            Text(monitor.snapshot.isStale ? "Showing the last known charge. Live power readings are unavailable."
                 : monitor.snapshot.displayDetail)
                .font(AppTypography.secondary).foregroundStyle(.secondary)
        }
    }
    private var metrics: some View {
        let snapshot = monitor.snapshot
        return VStack(spacing: 8) {
            HStack(spacing: 10) {
                MetricBox(label: "Mac", value: ReadingFormat.watts(snapshot.systemPowerWatts), systemImage: "laptopcomputer")
                MetricBox(label: "Battery", value: ReadingFormat.watts(snapshot.batteryPowerWatts, signed: true),
                          systemImage: snapshot.batteryIcon)
                MetricBox(label: "Remaining", value: ReadingFormat.wattHours(snapshot.energy?.remainingWh),
                          systemImage: "bolt.circle")
                    .help("Estimated energy left in the battery, measured in watt-hours.")
            }
            let activeLimit = (snapshot.state == .paused || snapshot.state == .charging) && !snapshot.isStale
                ? snapshot.chargeLimitPercent : nil
            if snapshot.energy != nil || snapshot.chargingTimeEstimate != nil || activeLimit != nil {
                HStack {
                    if let energy = snapshot.energy {
                        Label("\(ReadingFormat.wattHours(energy.fullWh)) at full charge", systemImage: "battery.100percent")
                            .help(energy.usesLiveVoltage
                                ? "Estimated with live battery voltage. Both energy values can vary as voltage changes."
                                : "Estimated from the current full charge capacity and nominal battery voltage.")
                    }
                    Spacer()
                    if let minutes = snapshot.minutesRemaining {
                        Label("\(ReadingFormat.duration(minutes: minutes)) left at this rate", systemImage: "clock")
                    } else if let charging = snapshot.chargingTimeEstimate {
                        if charging.targetPercent < 100 {
                            Label("\(ReadingFormat.duration(minutes: charging.minutes)) to \(charging.targetPercent)% limit",
                                  systemImage: "clock")
                                .help(chargingHelp(charging))
                        } else {
                            Label("\(ReadingFormat.duration(minutes: charging.minutes)) until full", systemImage: "clock")
                                .help("Time to full charge reported by macOS.")
                        }
                    } else if let limit = activeLimit {
                        Label("\(limit)% charge limit",
                              systemImage: snapshot.state == .paused ? "pause.circle" : "bolt.circle")
                            .help("Active macOS charging limit while connected to power.")
                    }
                }
                .font(AppTypography.secondary).monospacedDigit().foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            }
        }
    }
    private func chargingHelp(_ estimate: ChargingTimeEstimate) -> String {
        var text = "Estimated at the current charge rate for macOS’s active \(estimate.targetPercent)% charge limit."
        if let full = estimate.fullChargeMinutes {
            text += " macOS estimates \(ReadingFormat.duration(minutes: full)) to 100%."
        }
        return text
    }
    private var healthRow: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: monitor.health.needsService ? "exclamationmark.triangle.fill" : "heart")
                .foregroundStyle(monitor.health.needsService ? Color.orange : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(monitor.health.title).font(AppTypography.section)
                Text(monitor.health.capacityText + (monitor.health.cycleCount.map { " · \($0.formatted()) cycles" } ?? ""))
                    .font(AppTypography.secondary).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Battery Settings") { SystemSettings.openBattery() }.font(AppTypography.body).buttonStyle(.borderless)
        }
    }
    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Spacer(minLength: 12)
                if let timestamp = monitor.snapshot.isAwaitingPowerData
                    ? monitor.snapshot.powerUpdatedAt : (monitor.snapshot.powerUpdatedAt ?? monitor.snapshot.timestamp) {
                    Text(monitor.snapshot.isStale || monitor.snapshot.isAwaitingPowerData ? "Last power reading" : "Power updated")
                    Text(timestamp, style: .time)
                }
            }
            if monitor.snapshot.quality == .partial && !monitor.snapshot.isStale && !monitor.snapshot.isAwaitingPowerData {
                Text("Some power readings are unavailable.")
            } else if monitor.snapshot.isCalculated {
                Text("Power includes calculated readings.")
            }
        }
        .font(AppTypography.secondary).foregroundStyle(.secondary)
    }
}

private struct MetricBox: View {
    let label: String
    let value: String
    let systemImage: String
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(label, systemImage: systemImage).font(AppTypography.body).foregroundStyle(.secondary)
            Text(value).font(AppTypography.reading).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        .background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
    }
}
