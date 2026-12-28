#if os(macOS)
import ArgusShared
import CoreFoundation
import Darwin
import Foundation
import IOKit

/// Best-effort user-space GPU and thermal sensor readings for v0.1 (ADR-002).
/// Never fails a collection cycle if a sensor is unavailable without privileges.
public actor GpuNpuThermalCollector: Collector {
    public let id = "gpu-npu-thermal"
    public let name = "GPU / NPU / Thermal"

    private let thermalReader: @Sendable () -> ThermalReading?

    public init() {
        self.thermalReader = Self.makeIOHIDThermalReader()
    }

    public func collect() async throws -> [CollectorSample] {
        let now = Date()
        var samples: [CollectorSample] = []

        if let gpuPercent = Self.readGpuUtilizationPercent() {
            samples.append(CollectorSample(timestamp: now, payload: .gpu(GpuMetrics(usagePercent: gpuPercent))))
        }

        if let thermal = thermalReader() {
            samples.append(CollectorSample(timestamp: now, payload: .thermal(thermal)))
        }

        return samples
    }

    private static func readGpuUtilizationPercent() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOAccelerator"),
            &iterator
        ) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            if let props = IORegistryEntryCreateCFProperty(
                service,
                "PerformanceStatistics" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? [String: Any] {
                for key in ["Device Utilization %", "Renderer Utilization %", "Tiler Utilization %"] {
                    if let number = props[key] as? NSNumber {
                        let value = number.doubleValue
                        if value.isFinite, (0.0...100.0).contains(value) {
                            return (value * 10).rounded() / 10
                        }
                    }
                }
            }
        }
        return nil
    }

    private static func makeIOHIDThermalReader() -> @Sendable () -> ThermalReading? {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let createClientSym = dlsym(handle, "IOHIDEventSystemClientCreate"),
              let setMatchingSym = dlsym(handle, "IOHIDEventSystemClientSetMatching"),
              let copyServicesSym = dlsym(handle, "IOHIDEventSystemClientCopyServices"),
              let copyEventSym = dlsym(handle, "IOHIDServiceClientCopyEvent"),
              let getFloatValueSym = dlsym(handle, "IOHIDEventGetFloatValue") else {
            return { nil }
        }

        typealias CreateClientFn = @convention(c) (CFAllocator?) -> CFTypeRef?
        typealias SetMatchingFn = @convention(c) (CFTypeRef, CFDictionary) -> Void
        typealias CopyServicesFn = @convention(c) (CFTypeRef) -> CFArray?
        typealias CopyEventFn = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> CFTypeRef?
        typealias GetFloatValueFn = @convention(c) (CFTypeRef, Int32) -> Double

        let createClient = unsafeBitCast(createClientSym, to: CreateClientFn.self)
        let setMatching = unsafeBitCast(setMatchingSym, to: SetMatchingFn.self)
        let copyServices = unsafeBitCast(copyServicesSym, to: CopyServicesFn.self)
        let copyEvent = unsafeBitCast(copyEventSym, to: CopyEventFn.self)
        let getFloatValue = unsafeBitCast(getFloatValueSym, to: GetFloatValueFn.self)

        return {
            guard let client = createClient(kCFAllocatorDefault) else {
                return nil
            }
            let matching: [String: Any] = [
                "PrimaryUsagePage": 0xff00,
                "PrimaryUsage": 5,
            ]
            setMatching(client, matching as CFDictionary)
            guard let services = copyServices(client) as? [AnyObject], !services.isEmpty else {
                return nil
            }

            let temperatureEventType: Int64 = 15 // kIOHIDEventTypeTemperature
            let temperatureField: Int32 = 15 << 16 // IOHIDEventFieldBase(kIOHIDEventTypeTemperature)

            var readings: [Double] = []
            readings.reserveCapacity(services.count)
            for service in services {
                guard let event = copyEvent(service, temperatureEventType, 0, 0) else {
                    continue
                }
                let celsius = getFloatValue(event, temperatureField)
                if celsius.isFinite, (15.0...115.0).contains(celsius) {
                    readings.append(celsius)
                }
            }

            guard !readings.isEmpty else {
                return nil
            }
            let average = readings.reduce(0, +) / Double(readings.count)
            let rounded = (average * 10).rounded() / 10
            return ThermalReading(sensor: "SoC Average", celsius: rounded)
        }
    }
}
#endif
