import XCTest
@testable import CareCore

final class ResourceMonitorTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let gib: UInt64 = 1_073_741_824

    private func sample(cpu: Double? = 10, memory: UInt64? = 5, disk: UInt64? = 50) -> ResourceSample {
        ResourceSample(cpuPercent: cpu, availableMemoryBytes: memory.map { $0 * gib },
                       freeDiskBytes: disk.map { $0 * gib })
    }

    private func check(_ policy: inout ThresholdPolicy, _ value: ResourceSample, _ seconds: Int) -> Bool {
        policy.shouldTrigger(sample: value, cpuThreshold: 90, memoryFloorGiB: 2, diskFloorGiB: 10,
                             now: start.addingTimeInterval(Double(seconds)))
    }

    func testCPUTickPercentIncludesNiceAndHandlesCounterWrap() {
        let previous = CPUTicks(user: UInt32.max - 4, system: 10, idle: 20, nice: 4)
        let current = CPUTicks(user: 5, system: 15, idle: 80, nice: 29)
        XCTAssertEqual(current.percent(since: previous), 40)
        XCTAssertNil(current.percent(since: current))
    }

    func testLiveFirstSample() throws {
        let first = ResourceMonitor().sample()
        XCTAssertNil(first.cpuPercent)
        XCTAssertLessThanOrEqual(try XCTUnwrap(first.availableMemoryBytes), ProcessInfo.processInfo.physicalMemory)
        XCTAssertNotNil(first.freeDiskBytes)
    }

    func testEveryThresholdFiresAtExactBoundaryAfterThirtySeconds() {
        for breach in [sample(cpu: 90), sample(memory: 2), sample(disk: 10)] {
            var policy = ThresholdPolicy()
            for t in stride(from: 0, to: 30, by: 5) { XCTAssertFalse(check(&policy, breach, t)) }
            XCTAssertTrue(check(&policy, breach, 30))
            for t in stride(from: 35, through: 2000, by: 5) { XCTAssertFalse(check(&policy, breach, t)) }
        }
    }

    func testDifferentMetricsDoNotCombineAndMissingMetricBreaksContinuity() {
        var policy = ThresholdPolicy()
        for t in stride(from: 0, through: 20, by: 5) {
            XCTAssertFalse(check(&policy, sample(cpu: 95), t))
        }
        for t in stride(from: 25, through: 50, by: 5) {
            XCTAssertFalse(check(&policy, sample(memory: 1), t))
        }
        XCTAssertFalse(check(&policy, sample(memory: nil), 55))
        for t in stride(from: 60, to: 90, by: 5) { XCTAssertFalse(check(&policy, sample(memory: 1), t)) }
        XCTAssertTrue(check(&policy, sample(memory: 1), 90))
    }

    func testRecoveryRequiresObservedNormalAndRespectsCooldown() {
        var policy = ThresholdPolicy()
        for t in stride(from: 0, to: 30, by: 5) { XCTAssertFalse(check(&policy, sample(disk: 0), t)) }
        XCTAssertTrue(check(&policy, sample(disk: 0), 30))
        XCTAssertFalse(check(&policy, sample(disk: nil), 35))
        // Missing data and sleep do not re-arm a latched episode.
        for t in stride(from: 1400, through: 1850, by: 5) { XCTAssertFalse(check(&policy, sample(disk: 0), t)) }
        XCTAssertFalse(check(&policy, sample(), 1855))
        for t in stride(from: 1860, to: 1890, by: 5) { XCTAssertFalse(check(&policy, sample(cpu: 100), t)) }
        XCTAssertTrue(check(&policy, sample(cpu: 100), 1890))
        XCTAssertFalse(check(&policy, sample(), 1895))
        for t in stride(from: 1900, to: 3690, by: 5) { XCTAssertFalse(check(&policy, sample(memory: 0), t)) }
        XCTAssertTrue(check(&policy, sample(memory: 0), 3690))
    }

    func testSleepAndBackwardClockRestartObservation() {
        var policy = ThresholdPolicy()
        for t in [0, 5, 10, 15, 20, 1000, 1005, 1010, 1015, 900, 905, 910, 915, 920, 925] {
            XCTAssertFalse(check(&policy, sample(cpu: 100), t))
        }
        XCTAssertTrue(check(&policy, sample(cpu: 100), 930))
        policy.reset()
        for t in stride(from: 935, to: 2730, by: 5) { XCTAssertFalse(check(&policy, sample(cpu: 100), t)) }
        XCTAssertTrue(check(&policy, sample(cpu: 100), 2730))
    }

    func testRelaunchRespectsPreviousTrigger() {
        var policy = ThresholdPolicy(lastTrigger: start)
        for t in stride(from: 10, to: 1800, by: 5) {
            XCTAssertFalse(check(&policy, sample(memory: 0), t))
        }
        XCTAssertTrue(check(&policy, sample(memory: 0), 1800))
    }

    func testDisabledMetricsDoNotBlockRecovery() {
        var policy = ThresholdPolicy()
        func cpuOnly(_ percent: Double, at seconds: Int) -> Bool {
            policy.shouldTrigger(sample: sample(cpu: percent, memory: nil, disk: 0), cpuThreshold: 90,
                                 memoryFloorGiB: 2, diskFloorGiB: 10,
                                 now: start.addingTimeInterval(Double(seconds)), cpuEnabled: true,
                                 memoryEnabled: false, diskEnabled: false)
        }
        for t in stride(from: 0, to: 30, by: 5) { XCTAssertFalse(cpuOnly(100, at: t)) }
        XCTAssertTrue(cpuOnly(100, at: 30))
        XCTAssertFalse(cpuOnly(10, at: 35))
        for t in stride(from: 1800, to: 1830, by: 5) { XCTAssertFalse(cpuOnly(100, at: t)) }
        XCTAssertTrue(cpuOnly(100, at: 1830))
    }
}
