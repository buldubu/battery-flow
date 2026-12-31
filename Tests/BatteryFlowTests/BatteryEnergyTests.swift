import Foundation
import IOKit.ps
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

    @Test func chargingTimeUsesMacOSTimeToFullAndRejectsSentinels() throws {
        let fromIOPS = BatteryTelemetryReader.decode(
            ["ExternalConnected": true, "IsCharging": true, "AvgTimeToFull": 74,
             "PowerTelemetryData": ["SystemPowerIn": 20000, "BatteryPower": 10000, "SystemLoad": 10000]],
            powerSource: [kIOPSPowerSourceStateKey: kIOPSACPowerValue, kIOPSIsChargingKey: true,
                          kIOPSTimeToFullChargeKey: 77])
        let snapshot = PowerMath.snapshot(from: fromIOPS)
        let estimate = try #require(snapshot.chargingTimeEstimate)
        #expect(estimate == ChargingTimeEstimate(minutes: 77, targetPercent: 100, fullChargeMinutes: 77, isLinearEstimate: false))

        // Fallback to AvgTimeToFull when IOPS omits the key, while rejecting 65535 and non-positive sentinels.
        let fromRegistry = BatteryTelemetryReader.decode(
            ["ExternalConnected": true, "IsCharging": true, "AvgTimeToFull": 42,
             "PowerTelemetryData": ["SystemPowerIn": 20000, "BatteryPower": 10000, "SystemLoad": 10000]])
        #expect(PowerMath.snapshot(from: fromRegistry).chargingTimeEstimate?.minutes == 42)
        for sentinel in [-1, 0, 65535] {
            let invalid = BatteryTelemetryReader.decode(
                ["ExternalConnected": true, "IsCharging": true, "AvgTimeToFull": sentinel,
                 "PowerTelemetryData": ["SystemPowerIn": 20000, "BatteryPower": 10000, "SystemLoad": 10000]])
            #expect(PowerMath.snapshot(from: invalid).chargingTimeEstimate == nil)
        }
        // Explicit IOPS calculating (-1) must not fall back to a stale AvgTimeToFull.
        let calculating = BatteryTelemetryReader.decode(
            ["ExternalConnected": true, "IsCharging": true, "AvgTimeToFull": 42,
             "PowerTelemetryData": ["SystemPowerIn": 20000, "BatteryPower": 10000, "SystemLoad": 10000]],
            powerSource: [kIOPSPowerSourceStateKey: kIOPSACPowerValue, kIOPSIsChargingKey: true,
                          kIOPSTimeToFullChargeKey: -1])
        #expect(PowerMath.snapshot(from: calculating).chargingTimeEstimate == nil)
    }

    @Test func activeChargeLimitDecodesPowerdPolicyArchiveSafely() throws {
        func policyPlist(bootUUID: String, policies: [[String: Any]]) throws -> Data {
            let archive: [String: Any] = ["$objects": ["$null"] + policies]
            let encodedPolicies = try PropertyListSerialization.data(fromPropertyList: archive, format: .binary, options: 0)
            let root: [String: Any] = ["bootSessionUUID": bootUUID, "policies": encodedPolicies]
            return try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        }

        let active = try policyPlist(bootUUID: "BOOT-1", policies: [
            ["soclimit": 95, "terminated": false],
            ["soclimit": 80, "terminated": false],
            ["soclimit": 50, "terminated": true]
        ])
        #expect(BatteryTelemetryReader.activeChargeLimit(from: active, bootSessionUUID: "BOOT-1") == 80)
        #expect(BatteryTelemetryReader.activeChargeLimit(from: active, bootSessionUUID: "BOOT-2") == nil)

        let fullOrTerminated = try policyPlist(bootUUID: "BOOT-1", policies: [
            ["soclimit": 100, "terminated": false],
            ["soclimit": 80, "terminated": true]
        ])
        #expect(BatteryTelemetryReader.activeChargeLimit(from: fullOrTerminated, bootSessionUUID: "BOOT-1") == nil)
        #expect(BatteryTelemetryReader.activeChargeLimit(from: Data("not a plist".utf8), bootSessionUUID: "BOOT-1") == nil)

        // Charge limit only applies while connected to external power.
        let disconnected = BatteryTelemetryReader.decode(
            ["ExternalConnected": false, "IsCharging": false],
            chargingPolicyData: active, bootSessionUUID: "BOOT-1")
        #expect(disconnected.chargeLimitPercent == nil)
        let connected = BatteryTelemetryReader.decode(
            ["ExternalConnected": true, "IsCharging": true],
            chargingPolicyData: active, bootSessionUUID: "BOOT-1")
        #expect(connected.chargeLimitPercent == 80)
    }

    @Test func chargingTimeAccountsForActiveLimitAndBoundsByMacOSFullTime() throws {
        var raw = telemetry()
        raw.externalConnected = true
        raw.isCharging = true
        raw.chargePercent = 70
        raw.capacity = BatteryCapacity(current: 2100, full: 3000)
        raw.nominalMillivolts = 12_000 // 36 Wh full
        raw.directAdapterPowerMilliwatts = 22_000
        raw.directBatteryPowerMilliwatts = 12_000 // 12 W into battery
        raw.directSystemLoadMilliwatts = 10_000
        raw.timeToFullMinutes = 90
        raw.chargeLimitPercent = 80

        // 10% of 36 Wh = 3.6 Wh at 12 W => 18 minutes.
        let toCap = try #require(PowerMath.snapshot(from: raw).chargingTimeEstimate)
        #expect(toCap == ChargingTimeEstimate(minutes: 18, targetPercent: 80, fullChargeMinutes: 90, isLinearEstimate: true))

        // Slow charging must not claim a longer time to the cap than macOS estimates to 100%.
        raw.directAdapterPowerMilliwatts = 11_000
        raw.directBatteryPowerMilliwatts = 1_000 // linear would be 216 min
        #expect(PowerMath.snapshot(from: raw).chargingTimeEstimate?.minutes == 90)

        // Charging past the cap (e.g. Charge to Full Now) falls back to macOS's 100% estimate.
        raw.chargePercent = 85
        let pastCap = try #require(PowerMath.snapshot(from: raw).chargingTimeEstimate)
        #expect(pastCap == ChargingTimeEstimate(minutes: 90, targetPercent: 100, fullChargeMinutes: 90, isLinearEstimate: false))

        // Stale or waiting states hide charging estimates and limits.
        let stale = PowerMath.snapshot(from: raw).stale(message: "offline")
        #expect(stale.timeToFullMinutes == nil)
        #expect(stale.chargeLimitPercent == nil)
        #expect(stale.chargingTimeEstimate == nil)
        var waiting = PowerMath.snapshot(from: raw)
        waiting.isAwaitingPowerData = true
        #expect(waiting.chargingTimeEstimate == nil)
    }

    @Test func activeChargeLimitDoesNotFallBackToFullTimeAtLimitOrWithoutPower() {
        var raw = telemetry()
        raw.externalConnected = true
        raw.isCharging = true
        raw.chargePercent = 80
        raw.timeToFullMinutes = 45
        raw.chargeLimitPercent = 80
        raw.directAdapterPowerMilliwatts = 15_000
        raw.directBatteryPowerMilliwatts = 5_000
        raw.directSystemLoadMilliwatts = 10_000
        // Topping off at the active 80% limit must not claim "45m until full (100%)".
        #expect(PowerMath.snapshot(from: raw).chargingTimeEstimate == nil)

        // Below the active 80% limit without live battery watts also avoids falling back to 100%.
        raw.chargePercent = 70
        raw.directAdapterPowerMilliwatts = nil
        raw.directBatteryPowerMilliwatts = nil
        raw.directSystemLoadMilliwatts = nil
        raw.voltageMillivolts = nil
        raw.amperageMilliamps = nil
        raw.systemVoltageInMillivolts = nil
        raw.systemCurrentInMilliamps = nil
        #expect(PowerMath.snapshot(from: raw).chargingTimeEstimate == nil)
    }
}
