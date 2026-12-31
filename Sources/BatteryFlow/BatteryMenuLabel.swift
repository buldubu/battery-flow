import AppKit
import SwiftUI

struct BatteryMenuLabel: View {
    @ObservedObject var monitor: PowerMonitor
    @ObservedObject var preferences: AppPreferences

    var body: some View {
        // MenuBarExtra extracts a native status-item image; sibling images are not a reliable label.
        let readout = preferences.menuBarReadout
        let text = BatteryMenuImage.labelText(for: monitor.snapshot, readout: readout)
        let extra = text.isEmpty || text == monitor.snapshot.chargeText ? "" : ", \(text)"
        Image(nsImage: BatteryMenuImage.image(for: monitor.snapshot, readout: readout))
            .renderingMode(.template)
            .accessibilityLabel("Battery Flow, \(monitor.snapshot.chargeText), \(monitor.snapshot.displayTitle)\(extra)")
            .help("Battery Flow — \(monitor.snapshot.displayTitle), \(monitor.snapshot.chargeText)\(extra)")
    }
}

@MainActor
enum BatteryMenuImage {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 96
        return cache
    }()

    static func image(for snapshot: PowerSnapshot, showPercentage: Bool) -> NSImage {
        image(for: snapshot, readout: showPercentage ? .percentage : .iconOnly)
    }

    static func image(for snapshot: PowerSnapshot, readout: MenuBarReadout) -> NSImage {
        let symbol = symbol(for: snapshot)
        let charging = snapshot.state == .charging && !snapshot.isStale
        let text = labelText(for: snapshot, readout: readout)
        let key = "\(symbol)|\(text)|\(charging ? snapshot.chargeText : "")" as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular),
            .foregroundColor: NSColor.black
        ]
        let textSize = text.isEmpty ? .zero : NSAttributedString(string: text, attributes: textAttributes).size()
        let iconWidth: CGFloat = symbol == "sailboat.fill" ? 18 : 25
        let width = iconWidth + (text.isEmpty ? 0 : 4 + ceil(textSize.width))
        let chargePercent = snapshot.chargePercent
        let image = NSImage(size: NSSize(width: width, height: 18), flipped: false) { _ in
            if charging {
                Self.drawChargingBattery(percent: chargePercent)
            } else {
                let bounds = symbol == "powerplug.fill"
                    ? NSRect(x: 3.5, y: 2, width: 18, height: 14)
                    : NSRect(x: 0, y: 0, width: iconWidth, height: 18)
                Self.drawSymbol(symbol, in: bounds)
            }
            if !text.isEmpty {
                let attributed = NSAttributedString(string: text, attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular),
                    .foregroundColor: NSColor.black
                ])
                attributed.draw(at: NSPoint(x: iconWidth + 4, y: floor((18 - attributed.size().height) / 2)))
            }
            return true
        }
        image.isTemplate = true
        cache.setObject(image, forKey: key)
        return image
    }

    static func labelText(for snapshot: PowerSnapshot, readout: MenuBarReadout) -> String {
        switch readout {
        case .iconOnly:
            return ""
        case .percentage:
            return snapshot.chargeText
        case .power:
            guard !snapshot.isStale, !snapshot.isAwaitingPowerData, snapshot.quality != .inconsistent else {
                return "—"
            }
            if snapshot.state == .onBattery || snapshot.state == .charging || snapshot.state == .supplementing,
               let battery = snapshot.batteryPowerWatts, abs(battery) > 0.2 {
                return ReadingFormat.watts(battery, signed: true)
            }
            if let system = snapshot.systemPowerWatts {
                return ReadingFormat.watts(system)
            }
            return "—"
        case .timeRemaining:
            if let minutes = snapshot.minutesRemaining {
                return ReadingFormat.duration(minutes: minutes)
            }
            if let charging = snapshot.chargingTimeEstimate {
                return ReadingFormat.duration(minutes: charging.minutes)
            }
            return snapshot.chargeText
        case .percentageAndPower:
            let power = labelText(for: snapshot, readout: .power)
            return power == "—" ? snapshot.chargeText : "\(snapshot.chargeText) · \(power)"
        }
    }

    static func symbol(for snapshot: PowerSnapshot) -> String {
        guard snapshot.state != .unavailable, !snapshot.isStale else { return "questionmark.circle" }
        if snapshot.isConnecting { return "powerplug.fill" }
        return snapshot.state == .paused ? "sailboat.fill" : snapshot.batteryIcon
    }

    private static func drawChargingBattery(percent: Int?) {
        NSColor.black.setFill()
        NSColor.black.setStroke()
        let outline = NSBezierPath(roundedRect: NSRect(x: 1.25, y: 4, width: 21, height: 10),
                                   xRadius: 2.5, yRadius: 2.5)
        outline.lineWidth = 1.0
        outline.stroke()
        NSBezierPath(roundedRect: NSRect(x: 23.25, y: 7, width: 1.5, height: 4),
                     xRadius: 0.8, yRadius: 0.8).fill()

        let fraction = CGFloat(percent.flatMap { (0...100).contains($0) ? $0 : nil } ?? 0) / 100
        let interior = NSRect(x: 3.25, y: 5.75, width: 17, height: 6.5)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: interior, xRadius: 0.8, yRadius: 0.8).addClip()
        NSRect(x: interior.minX, y: interior.minY, width: interior.width * fraction, height: interior.height).fill()
        NSGraphicsContext.restoreGraphicsState()

        // Clear a narrow halo so the centered bolt stays legible across filled and empty areas.
        let bolt = NSBezierPath()
        bolt.move(to: NSPoint(x: 13.2, y: 15))
        bolt.line(to: NSPoint(x: 8.25, y: 8.25))
        bolt.line(to: NSPoint(x: 11, y: 8.25))
        bolt.line(to: NSPoint(x: 9.75, y: 3))
        bolt.line(to: NSPoint(x: 15, y: 10))
        bolt.line(to: NSPoint(x: 12, y: 10))
        bolt.close()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.compositingOperation = .destinationOut
        bolt.lineWidth = 1.3
        bolt.lineJoinStyle = .round
        bolt.stroke()
        bolt.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.black.setFill()
        bolt.fill()
    }

    private static func drawSymbol(_ name: String, in bounds: NSRect) {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular)) else { return }
        let scale = min(bounds.width / symbol.size.width, bounds.height / symbol.size.height)
        let size = NSSize(width: symbol.size.width * scale, height: symbol.size.height * scale)
        symbol.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                              width: size.width, height: size.height))
    }
}
