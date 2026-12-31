import Foundation
import Testing
@testable import BatteryFlow

struct HistoryInspectionTests {
    @Test func rangeExcludesExpiredAndFutureObservationsAndIncludesBoundaries() {
        let offsets = [-3601.0, -3600, -60, 0, 1]
        let points = offsets.map { historyPoint(at: testDate.addingTimeInterval($0)) }
        let selected = HistoryAnalysis.observations(points, in: .hour, now: testDate)
        #expect(selected.map(\.id) == Array(points[1...3]).map(\.id))
    }

    @Test func inspectionSnapsToRecordedSamplesAcrossGapsAndReportsAveraging() throws {
        let points = [-1800.0, -1740, -1680, -60, 0].map { historyPoint(at: testDate.addingTimeInterval($0)) }
        let samples = HistoryAggregation.samples(points, range: .month, now: testDate)
        let first = try #require(samples.first)
        #expect(first.observationCount == 3)
        #expect(first.timestamp == points[0].timestamp)
        #expect(first.endTimestamp == points[2].timestamp)
        #expect(Set(samples.map(\.segment)).count == 2)
        let nearest = HistoryAnalysis.nearest(to: testDate.addingTimeInterval(-100), in: samples)
        #expect(nearest?.timestamp == points[3].timestamp)
        #expect(HistoryAnalysis.nearest(to: testDate, in: []) == nil)
    }

    @Test func summariesUseRawValidObservationsAndKeepLegitimateZeros() throws {
        var first = historyPoint()
        first.systemPowerWatts = 0
        first.adapterPowerWatts = 0
        var second = historyPoint()
        second.systemPowerWatts = 30
        second.adapterPowerWatts = 30
        var invalid = historyPoint()
        invalid.systemPowerWatts = 100
        invalid.chargePercent = 101
        let summary = HistorySummary(points: [first, second, invalid])
        #expect(summary.count == 3)
        #expect(summary.mac.average == 15)
        #expect(summary.mac.peak == 30)
        #expect(summary.charge.average == 80)
        #expect(HistorySummary(points: []).mac.average == nil)
        #expect(HistorySummary(points: []).macEnergyWh == nil)
    }

    @Test func summaryIntegratesContiguousEnergyAndSkipsSleepGaps() throws {
        // 61 points at 60 s spacing = exactly 1.0 hour at 12 W Mac load (12.0 Wh) and -12 W battery discharge.
        var segmentOne: [HistoryPoint] = (0...60).map { minute in
            var point = historyPoint(at: testDate.addingTimeInterval(Double(minute) * 60))
            point.externalConnected = false
            point.adapterPowerWatts = 0
            point.batteryPowerWatts = -12
            point.systemPowerWatts = 12
            return point
        }
        // After a 2-hour sleep gap (7200 s), 31 points at 60 s spacing = 0.5 hour at 10 W Mac load (+20 W charging).
        let gapStart = testDate.addingTimeInterval(60 * 60 + 7200)
        let segmentTwo: [HistoryPoint] = (0...30).map { minute in
            var point = historyPoint(at: gapStart.addingTimeInterval(Double(minute) * 60))
            point.externalConnected = true
            point.adapterPowerWatts = 30
            point.batteryPowerWatts = 20
            point.systemPowerWatts = 10
            return point
        }
        segmentOne.append(contentsOf: segmentTwo)
        let summary = HistorySummary(points: segmentOne)
        let macWh = try #require(summary.macEnergyWh)
        let chargedWh = try #require(summary.batteryChargedWh)
        let dischargedWh = try #require(summary.batteryDischargedWh)
        #expect(abs(macWh - 17.0) < 0.001)       // 12 Wh + 5 Wh; 2-hour gap excluded
        #expect(abs(chargedWh - 10.0) < 0.001)   // 20 W * 0.5 h
        #expect(abs(dischargedWh - 12.0) < 0.001) // 12 W * 1.0 h
    }

    @Test func csvContainsRawObservationsInUTCWithStableColumnsAndMissingValues() throws {
        var partial = historyPoint(at: testDate.addingTimeInterval(-60))
        partial.quality = .partial
        partial.batteryPowerWatts = nil
        partial.batterySource = .unavailable
        #expect(partial.temperatureCelsius == nil)
        partial.externalConnected = nil
        var current = historyPoint()
        current.temperatureCelsius = 30.5 // Legacy record
        let data = HistoryCSV.encode([current, partial])
        let csv = try #require(String(data: data, encoding: .utf8))
        let lines = csv.components(separatedBy: "\r\n")
        #expect(lines.count == 4)
        #expect(lines.last == "")
        let header = lines[0].components(separatedBy: ",")
        #expect(header.count == 15)
        #expect(header[0] == "timestamp_utc")
        #expect(header[4] == "temperature_celsius")
        let row = lines[1].components(separatedBy: ",")
        #expect(row.count == header.count)
        #expect(row[0].hasSuffix("Z"))
        #expect(ISO8601DateFormatter.withFractions.date(from: row[0]) == partial.timestamp)
        #expect(row[1] == partial.id.uuidString)
        #expect(row[4] == "")
        #expect(row[5] == "10.0")
        #expect(row[6] == "")
        #expect(row[8] == "")
        #expect(row[10] == "partial")
        #expect(row[13] == "unavailable")
        #expect(lines[2].contains(current.id.uuidString))
        #expect(lines[2].components(separatedBy: ",")[4] == "30.5")
        #expect(HistoryCSV.encode([]).split(separator: 0x0A).count == 1)
    }

    @Test func csvPreservesQualityWhileExcludingInvalidLegacyPower() throws {
        var invalid = historyPoint()
        invalid.quality = .legacy
        invalid.adapterPowerWatts = 100
        invalid.chargePercent = -1
        invalid.temperatureCelsius = 200
        let csv = try #require(String(data: HistoryCSV.encode([invalid]), encoding: .utf8))
        let row = csv.components(separatedBy: "\r\n")[1].components(separatedBy: ",")
        #expect(Array(row[3...7]) == ["", "", "", "", ""])
        #expect(row[10] == "legacy")
        #expect(row[11] == "false")
    }
}

private extension ISO8601DateFormatter {
    static var withFractions: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}
