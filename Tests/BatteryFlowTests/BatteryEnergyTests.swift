import Foundation
import Testing
@testable import BatteryFlow

struct BatteryEnergyTests {
    @Test func nestedCapacityAndAirRatingGiveStableEnergyIndependentOfDisplayedCharge() throws {
        var raw = BatteryTelemetryReader.decode([
            "CurrentCapacity": 55, "MaxCapacity": 100, "Voltage": 11428, "ExternalConnected": false,
            "BatteryData": ["DesignCapacity": 4382, "AppleRawCurrentCapacity": 1568,
                            "AppleRawMaxCapacity": 2969, "NominalChargeCapacity": 3099],
            "PowerTelemetryData": ["BatteryPower": -13500, "SystemLoad": 13500]
        ], model: "MacBookAir10,1")
        let value = PowerMath.snapshot(from: raw)
        let energy = try #require(value.energy)
        #expect(value.chargePercent == 55)
        #expect(!energy.usesLiveVoltage)
        #expect(ReadingFormat.wattHours(energy.remainingWh) == "17.9 Wh")
        #expect(ReadingFormat.wattHours(energy.fullWh) == "33.8 Wh")
        #expect(value.minutesRemaining == 79)
        #expect(ReadingFormat.duration(minutes: 79) == "1h 19m")
        raw.voltageMillivolts = 12000
        #expect(PowerMath.snapshot(from: raw).energy == energy)
    }

    @Test func matchedCapacityPairsAndVoltageFallback() throws {
        let root = BatteryTelemetryReader.decode([
            "AppleRawCurrentCapacity": 1000, "AppleRawMaxCapacity": 3000,
            "Voltage": 12000, "BatteryData": ["DesignVoltage": 11000, "DesignCapacity": 4382]
        ], model: "MacBookAir10,1")
        #expect(PowerMath.snapshot(from: root).energy?.remainingWh == 11)
        let nested = BatteryTelemetryReader.decode([
            "AppleRawCurrentCapacity": 1500, "Voltage": 12000,
            "BatteryData": ["AppleRawMaxCapacity": 2000, "RemainingCapacity": 1000,
                            "FullChargeCapacity": 3000, "DesignCapacity": 4382]
        ])
        let energy = try #require(PowerMath.snapshot(from: nested).energy)
        #expect(energy.usesLiveVoltage)
        #expect(energy.remainingWh == 12)
        #expect(energy.fullWh == 36)
    }

    @Test func percentagesSentinelsAndMissingVoltageDoNotInventEnergy() {
        let percent = BatteryTelemetryReader.decode(["CurrentCapacity": 55, "MaxCapacity": 100, "Voltage": 12000])
        #expect(PowerMath.snapshot(from: percent).energy == nil)
        #expect(BatteryCapacity(current: 55, full: 100) == nil)
        #expect(BatteryCapacity(current: -1, full: 3000) == nil)
        #expect(BatteryCapacity(current: 3001, full: 3000) == nil)
        var raw = telemetry()
        for invalid: Int64? in [nil, 0, .max] {
            raw.voltageMillivolts = invalid
            #expect(PowerMath.snapshot(from: raw).energy == nil)
        }
        #expect(ReadingFormat.wattHours(nil) == "—")
        raw.voltageMillivolts = 12000
        raw.capacity = BatteryCapacity(current: 0, full: 3000)
        #expect(PowerMath.snapshot(from: raw).energy?.remainingWh == 0)
    }

    @Test func runtimeRequiresFreshBatteryOnlyDischarge() {
        var value = PowerMath.snapshot(from: telemetry())
        value.battery = PowerReading(-10)
        for state in [PowerState.charging, .charged, .paused, .supplementing, .unavailable] {
            value.state = state
            #expect(value.minutesRemaining == nil)
        }
        value.state = .onBattery
        #expect(value.minutesRemaining == 173)
        #expect(value.stale(message: "offline").energy == nil)
        #expect(value.stale(message: "offline").minutesRemaining == nil)
        value.isAwaitingPowerData = true
        #expect(value.minutesRemaining == nil)
        value.isAwaitingPowerData = false
        value.battery = PowerReading(-0.2)
        #expect(value.minutesRemaining == nil)
        #expect(ReadingFormat.duration(minutes: 0) == "<1m")
        #expect(ReadingFormat.duration(minutes: 24) == "24m")
        #expect(ReadingFormat.duration(minutes: 60) == "1h")
    }
}
