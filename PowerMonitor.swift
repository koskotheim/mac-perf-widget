import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import Combine

struct PowerReading: Equatable {
    let externalConnected: Bool
    let isCharging: Bool
    let negotiatedWatts: Int
    let adapterVoltageV: Double
    let adapterCurrentA: Double
    let adapterName: String
    let adapterRatedWatts: Int?
    let batteryPercent: Int
    let batteryVoltageV: Double
    let batteryCurrentMA: Int64
    let batteryNetWatts: Double
    let batteryTempC: Double
    let cpuSpeedLimit: Int
    let cycleCount: Int
    let maxCapacityMAh: Int
    let designCapacityMAh: Int

    var healthPercent: Int {
        guard designCapacityMAh > 0 else { return 0 }
        return min(100, Int((Double(maxCapacityMAh) / Double(designCapacityMAh) * 100.0).rounded()))
    }

    var isUnderpoweredCable: Bool {
        guard externalConnected, let rated = adapterRatedWatts else { return false }
        return negotiatedWatts > 0 && negotiatedWatts < rated - 5
    }

    var statusLabel: String {
        if !externalConnected { return "On Battery" }
        if batteryNetWatts < -0.5 { return "Draining on AC" }
        if isCharging && batteryNetWatts > 0.5 { return "Charging" }
        if batteryPercent >= 99 { return "Fully Charged" }
        return "Not Charging"
    }

    static let empty = PowerReading(
        externalConnected: false,
        isCharging: false,
        negotiatedWatts: 0,
        adapterVoltageV: 0,
        adapterCurrentA: 0,
        adapterName: "No Adapter",
        adapterRatedWatts: nil,
        batteryPercent: 0,
        batteryVoltageV: 0,
        batteryCurrentMA: 0,
        batteryNetWatts: 0,
        batteryTempC: 0,
        cpuSpeedLimit: 100,
        cycleCount: 0,
        maxCapacityMAh: 0,
        designCapacityMAh: 0
    )
}

final class PowerMonitor: ObservableObject {
    @Published private(set) var reading: PowerReading = .empty
    @Published private(set) var history: [Double] = []

    /// Controlled by AppDelegate's unified coalesced scheduler
    var onIntervalChanged: ((TimeInterval) -> Void)?
    var refreshInterval: TimeInterval = 2.5 {
        didSet { onIntervalChanged?(refreshInterval) }
    }

    private let maxHistory = 30
    private let bgQueue = DispatchQueue(label: "local.kskotheim.powermon", qos: .utility)
    private var isSampling = false
    private static let wattsRegex = try? NSRegularExpression(pattern: #"(\d+)\s*W\b"#, options: .caseInsensitive)

    init() {
        refresh()
    }

    /// Runs IOKit/SMC queries strictly off the main thread so UI clicks are never blocked.
    func refresh() {
        bgQueue.async { [weak self] in
            guard let self, !self.isSampling else { return }
            self.isSampling = true
            defer { self.isSampling = false }

            let next = Self.samplePower()
            DispatchQueue.main.async {
                if next != self.reading {
                    self.reading = next
                }
                self.history.append(next.batteryNetWatts)
                if self.history.count > self.maxHistory {
                    self.history.removeFirst(self.history.count - self.maxHistory)
                }
            }
        }
    }

    private static func samplePower() -> PowerReading {
        var externalConnected = false
        var isCharging = false
        var negotiatedWatts = 0
        var adapterVoltageV = 0.0
        var adapterCurrentA = 0.0
        var adapterName = "No Adapter"
        var batteryPercent = 0
        var batteryVoltageV = 0.0
        var batteryCurrentMA: Int64 = 0
        var batteryTempC = 0.0
        var cycleCount = 0
        var maxCapacityMAh = 0
        var designCapacityMAh = 0

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            var propsRef: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let props = propsRef?.takeRetainedValue() as? [String: Any] {

                externalConnected = (props["ExternalConnected"] as? Bool) ?? false
                isCharging = (props["IsCharging"] as? Bool) ?? false
                cycleCount = (props["CycleCount"] as? Int) ?? 0
                maxCapacityMAh = (props["AppleRawMaxCapacity"] as? Int) ?? (props["MaxCapacity"] as? Int) ?? 0
                designCapacityMAh = (props["DesignCapacity"] as? Int) ?? 0

                if let voltageMV = props["Voltage"] as? Int {
                    batteryVoltageV = Double(voltageMV) / 1000.0
                }

                if let ampNum = props["InstantAmperage"] as? NSNumber {
                    batteryCurrentMA = Int64(bitPattern: ampNum.uint64Value)
                } else if let ampNum = props["Amperage"] as? NSNumber {
                    batteryCurrentMA = Int64(bitPattern: ampNum.uint64Value)
                }

                if let tempRaw = props["Temperature"] as? Int {
                    batteryTempC = Double(tempRaw) / 100.0
                }

                if let battData = props["BatteryData"] as? [String: Any],
                   let soc = battData["StateOfCharge"] as? Int {
                    batteryPercent = soc
                } else if let cur = props["CurrentCapacity"] as? Int,
                          let max = props["MaxCapacity"] as? Int, max > 0 {
                    batteryPercent = Int((Double(cur) / Double(max) * 100.0).rounded())
                }

                if let adapter = props["AdapterDetails"] as? [String: Any] {
                    negotiatedWatts = (adapter["Watts"] as? Int) ?? 0
                    if let mv = adapter["AdapterVoltage"] as? Int {
                        adapterVoltageV = Double(mv) / 1000.0
                    }
                    if let ma = adapter["Current"] as? Int {
                        adapterCurrentA = Double(ma) / 1000.0
                    }
                    if let name = adapter["Name"] as? String, !name.isEmpty {
                        adapterName = name
                    } else if let desc = adapter["Description"] as? String, !desc.isEmpty {
                        adapterName = desc
                    } else if externalConnected {
                        adapterName = "USB-C Power Adapter"
                    }
                }
            }
        }

        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef],
           let first = list.first,
           let desc = IOPSGetPowerSourceDescription(info, first)?.takeUnretainedValue() as? [String: Any],
           let cap = desc[kIOPSCurrentCapacityKey] as? Int {
            batteryPercent = cap
        }

        if externalConnected && negotiatedWatts == 0,
           let adapterDict = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] {
            negotiatedWatts = (adapterDict[kIOPSPowerAdapterWattsKey] as? Int) ?? 0
            if let mv = adapterDict["AdapterVoltage"] as? Int, adapterVoltageV == 0 {
                adapterVoltageV = Double(mv) / 1000.0
            }
            if let ma = adapterDict[kIOPSPowerAdapterCurrentKey] as? Int, adapterCurrentA == 0 {
                adapterCurrentA = Double(ma) / 1000.0
            }
        }

        let ratedWatts = parseRatedWatts(from: adapterName)
        let netWatts = (batteryVoltageV * Double(batteryCurrentMA)) / 1000.0

        var cpuSpeedLimit = 100
        var cpuStatusRef: Unmanaged<CFDictionary>?
        if IOPMCopyCPUPowerStatus(&cpuStatusRef) == kIOReturnSuccess,
           let cpuStatus = cpuStatusRef?.takeRetainedValue() as? [String: Any],
           let speed = cpuStatus[kIOPMCPUPowerLimitProcessorSpeedKey] as? Int {
            cpuSpeedLimit = speed
        }

        return PowerReading(
            externalConnected: externalConnected,
            isCharging: isCharging,
            negotiatedWatts: externalConnected ? negotiatedWatts : 0,
            adapterVoltageV: externalConnected ? adapterVoltageV : 0,
            adapterCurrentA: externalConnected ? adapterCurrentA : 0,
            adapterName: externalConnected ? adapterName : "Battery Power",
            adapterRatedWatts: externalConnected ? ratedWatts : nil,
            batteryPercent: batteryPercent,
            batteryVoltageV: batteryVoltageV,
            batteryCurrentMA: batteryCurrentMA,
            batteryNetWatts: netWatts,
            batteryTempC: batteryTempC,
            cpuSpeedLimit: cpuSpeedLimit,
            cycleCount: cycleCount,
            maxCapacityMAh: maxCapacityMAh,
            designCapacityMAh: designCapacityMAh
        )
    }

    private static func parseRatedWatts(from name: String) -> Int? {
        guard let regex = wattsRegex else { return nil }
        let range = NSRange(name.startIndex..., in: name)
        guard let match = regex.firstMatch(in: name, range: range),
              let numRange = Range(match.range(at: 1), in: name) else {
            return nil
        }
        return Int(name[numRange])
    }
}
