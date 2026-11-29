import Darwin
import Foundation

public struct ResourceSample: Sendable {
    public let cpuPercent: Double?
    public let availableMemoryBytes: UInt64?
    public let freeDiskBytes: UInt64?

    public init(cpuPercent: Double?, availableMemoryBytes: UInt64?, freeDiskBytes: UInt64?) {
        self.cpuPercent = cpuPercent
        self.availableMemoryBytes = availableMemoryBytes
        self.freeDiskBytes = freeDiskBytes
    }
}

struct CPUTicks {
    let user: UInt32
    let system: UInt32
    let idle: UInt32
    let nice: UInt32

    func percent(since previous: CPUTicks) -> Double? {
        // Mach exposes wrapping, unsigned 32-bit tick counters.
        let busy = UInt64(user &- previous.user)
            + UInt64(system &- previous.system)
            + UInt64(nice &- previous.nice)
        let total = busy + UInt64(idle &- previous.idle)
        return total > 0 ? Double(busy) * 100 / Double(total) : nil
    }
}

public final class ResourceMonitor {
    private let host = mach_host_self()
    private let lock = NSLock()
    private var previousTicks: CPUTicks?
    private var lastSampleDate: Date?

    public init() {}

    deinit {
        mach_port_deallocate(mach_task_self_, host)
    }

    public func sample() -> ResourceSample {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        let ticks = readTicks()
        var cpu: Double?
        if let previousTicks, let ticks, let lastSampleDate,
           (0...ThresholdPolicy.maximumGap).contains(now.timeIntervalSince(lastSampleDate)) {
            cpu = ticks.percent(since: previousTicks)
        }
        previousTicks = ticks
        lastSampleDate = now

        return ResourceSample(
            cpuPercent: cpu,
            availableMemoryBytes: readFreeMemory(),
            freeDiskBytes: Self.freeDiskBytes()
        )
    }

    public static func freeDiskBytes() -> UInt64? {
        // NSURL may cache resource values, so request a fresh URL for each sample.
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let disk = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        return disk.flatMap { UInt64(exactly: $0) }
    }

    private func readTicks() -> CPUTicks? {
        var info = host_cpu_load_info_data_t()
        let capacity = MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count == capacity else { return nil }
        let ticks = info.cpu_ticks
        return CPUTicks(user: ticks.0, system: ticks.1, idle: ticks.2, nice: ticks.3)
    }

    private func readFreeMemory() -> UInt64? {
        var info = vm_statistics64_data_t()
        let capacity = MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        var pageSize: vm_size_t = 0
        guard result == KERN_SUCCESS, count > 0,
              host_page_size(host, &pageSize) == KERN_SUCCESS, pageSize > 0 else { return nil }
        // XNU's free_count already includes speculative pages.
        return UInt64(info.free_count) * UInt64(pageSize)
    }
}

public struct ThresholdPolicy: Sendable {
    fileprivate static let maximumGap: TimeInterval = 12
    private enum Metric: CaseIterable, Sendable { case cpu, memory, disk }
    private var breachStarts: [Metric: Date] = [:]
    private var lastSample: Date?
    private var lastTrigger: Date?
    private var firedDuringEpisode = false

    public init(lastTrigger: Date? = nil) {
        self.lastTrigger = lastTrigger
    }

    /// Start observing a fresh episode after settings change, keeping the last run's cooldown.
    public mutating func reset() {
        breachStarts.removeAll()
        firedDuringEpisode = false
    }

    public mutating func shouldTrigger(sample: ResourceSample, cpuThreshold: Double,
                                       memoryFloorGiB: Double, diskFloorGiB: Double, now: Date,
                                       cpuEnabled: Bool = true, memoryEnabled: Bool = true,
                                       diskEnabled: Bool = true) -> Bool {
        let giB = 1_073_741_824.0
        if let lastSample {
            let gap = now.timeIntervalSince(lastSample)
            if gap < 0 || gap > Self.maximumGap { breachStarts.removeAll() }
        }
        if let lastTrigger, lastTrigger > now { self.lastTrigger = now }
        lastSample = now

        var allNormal = true
        for metric in Metric.allCases {
            let enabled: Bool
            switch metric {
            case .cpu: enabled = cpuEnabled
            case .memory: enabled = memoryEnabled
            case .disk: enabled = diskEnabled
            }
            guard enabled else {
                breachStarts.removeValue(forKey: metric)
                continue
            }
            let breach: Bool?
            switch metric {
            case .cpu:
                breach = sample.cpuPercent.flatMap {
                    guard (0...100).contains($0), (0...100).contains(cpuThreshold) else { return nil }
                    return $0 >= cpuThreshold
                }
            case .memory:
                breach = memoryFloorGiB.isFinite && memoryFloorGiB >= 0
                    ? sample.availableMemoryBytes.map { Double($0) / giB <= memoryFloorGiB } : nil
            case .disk:
                breach = diskFloorGiB.isFinite && diskFloorGiB >= 0
                    ? sample.freeDiskBytes.map { Double($0) / giB < diskFloorGiB } : nil
            }
            if breach == true {
                if breachStarts[metric] == nil { breachStarts[metric] = now }
            } else {
                breachStarts.removeValue(forKey: metric)
            }
            // A failed measurement does not establish recovery.
            if breach != false { allNormal = false }
        }
        if allNormal { firedDuringEpisode = false }
        guard lastTrigger.map({ now.timeIntervalSince($0) >= 30 * 60 }) ?? true else { return false }
        // New cleanup candidates can appear while free disk space remains below the target.
        let sustainedBreach = breachStarts.contains { metric, start in
            (!firedDuringEpisode || metric == .disk) && now.timeIntervalSince(start) >= 30
        }
        guard sustainedBreach else { return false }
        firedDuringEpisode = true
        lastTrigger = now
        return true
    }
}
