#if os(macOS)
import ArgusShared
import CoreGraphics
import Darwin
import Foundation

/// Network throughput and display brightness — both readable in user space.
public actor NetworkBrightnessCollector: Collector {
    public let id = "network-brightness"
    public let name = "Network & Brightness"

    private struct ByteTotals: Sendable {
        let timestamp: Date
        let bytesIn: UInt64
        let bytesOut: UInt64
    }

    private var previousTotals: ByteTotals?
    private let brightnessReader: @Sendable () -> Double?

    public init() {
        self.brightnessReader = Self.makeBrightnessReader()
    }

    public func collect() async throws -> [CollectorSample] {
        let now = Date()
        var samples: [CollectorSample] = []

        if let totals = Self.readInterfaceBytes(at: now) {
            if let prev = previousTotals {
                let elapsed = totals.timestamp.timeIntervalSince(prev.timestamp)
                if elapsed > 0.05 {
                    let deltaIn = totals.bytesIn >= prev.bytesIn ? totals.bytesIn - prev.bytesIn : 0
                    let deltaOut = totals.bytesOut >= prev.bytesOut ? totals.bytesOut - prev.bytesOut : 0
                    let rateIn = Int(min(Double(deltaIn) / elapsed, Double(Int.max)))
                    let rateOut = Int(min(Double(deltaOut) / elapsed, Double(Int.max)))
                    samples.append(
                        CollectorSample(
                            timestamp: now,
                            payload: .network(NetworkThroughput(bytesPerSecondIn: rateIn, bytesPerSecondOut: rateOut))
                        )
                    )
                }
            } else {
                samples.append(
                    CollectorSample(
                        timestamp: now,
                        payload: .network(NetworkThroughput(bytesPerSecondIn: 0, bytesPerSecondOut: 0))
                    )
                )
            }
            previousTotals = totals
        }

        if let level = brightnessReader(), (0.0...1.0).contains(level) {
            let rounded = (level * 100).rounded() / 100
            samples.append(
                CollectorSample(timestamp: now, payload: .brightness(DisplayBrightness(level: rounded)))
            )
        }

        return samples
    }

    private static func readInterfaceBytes(at timestamp: Date) -> ByteTotals? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else {
            return nil
        }
        defer { freeifaddrs(head) }

        var totalIn: UInt64 = 0
        var totalOut: UInt64 = 0
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let ifa = current.pointee
            let flags = Int32(ifa.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp, !isLoopback, let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
               let dataPtr = ifa.ifa_data {
                let ifData = dataPtr.assumingMemoryBound(to: if_data.self).pointee
                totalIn &+= UInt64(ifData.ifi_ibytes)
                totalOut &+= UInt64(ifData.ifi_obytes)
            }
            cursor = ifa.ifa_next
        }

        return ByteTotals(timestamp: timestamp, bytesIn: totalIn, bytesOut: totalOut)
    }

    private static func makeBrightnessReader() -> @Sendable () -> Double? {
        let handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY)
        guard let handle,
              let symbol = dlsym(handle, "CoreDisplay_DisplayGetUserBrightness") else {
            return { nil }
        }
        typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID) -> Double
        let fn = unsafeBitCast(symbol, to: GetBrightnessFn.self)
        return {
            let value = fn(CGMainDisplayID())
            guard value.isFinite, (0.0...1.0).contains(value) else { return nil }
            return value
        }
    }
}
#endif
