import Darwin
import Foundation
import XCTest
@testable import CareCore

final class JobGateTests: XCTestCase {
    private var directory: URL!
    private var gate: JobGate!
    private var jobs = [Process]()
    private let normal = ResourceSample(cpuPercent: 17, availableMemoryBytes: 4 * 1_073_741_824, freeDiskBytes: nil)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        gate = JobGate(directory: directory)
    }

    override func tearDownWithError() throws {
        for child in jobs where child.isRunning { child.terminate(); child.waitUntilExit() }
        try? FileManager.default.removeItem(at: directory)
    }

    private func process() throws -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["300"]
        try child.run()
        jobs.append(child)
        return child
    }

    func testAdmissionHonorsFIFOAndSlotsAreReclaimedOnExitOrKill() throws {
        let a = try process(), b = try process(), c = try process()
        let other = JobGate(directory: directory)
        let first = try gate.enqueue(command: "/private/first", pid: a.processIdentifier)
        let second = try other.enqueue(command: "second", pid: b.processIdentifier)
        let third = try gate.enqueue(command: "third", pid: c.processIdentifier)
        if case .admitted = try gate.admit(second, sample: normal) { XCTFail("Cannot jump the queue") }
        XCTAssertEqual(try gate.admit(first, sample: normal), .admitted)
        XCTAssertEqual(try other.admit(second, sample: normal), .admitted)
        if case .admitted = try gate.admit(third, sample: normal) { XCTFail("Limit exceeded") }
        XCTAssertEqual(try other.snapshot().running.map(\.command), ["first", "second"])
        XCTAssertEqual(kill(a.processIdentifier, SIGKILL), 0)
        a.waitUntilExit()
        XCTAssertEqual(try gate.admit(third, sample: normal), .admitted)
        XCTAssertEqual(try gate.snapshot().running.map(\.command), ["second", "third"])
    }

    func testHighLoadLowMemoryAndMissingMeasurementsWaitWithoutConsumingSlot() throws {
        let id = try gate.enqueue(command: "self")
        for sample in [
            ResourceSample(cpuPercent: 90, availableMemoryBytes: UInt64.max, freeDiskBytes: nil),
            ResourceSample(cpuPercent: 10, availableMemoryBytes: 1, freeDiskBytes: nil),
            ResourceSample(cpuPercent: nil, availableMemoryBytes: nil, freeDiskBytes: nil)
        ] {
            if case .admitted = try gate.admit(id, sample: sample) { XCTFail("Pressure should block admission") }
            XCTAssertTrue(try gate.snapshot().running.isEmpty)
        }
        XCTAssertEqual(try gate.admit(id, sample: normal), .admitted)
    }

    func testConfigurationChangesApplyToExistingQueueAndPersist() throws {
        let missing = ResourceSample(cpuPercent: nil, availableMemoryBytes: nil, freeDiskBytes: nil)
        let reduced = JobGateConfiguration(maxConcurrent: 1, cpuCeiling: 100, memoryFloorGiB: 0)
        let a = try process(), b = try process()
        let first = try gate.enqueue(command: "first", pid: a.processIdentifier)
        let second = try gate.enqueue(command: "second", pid: b.processIdentifier)
        try gate.configure(reduced)
        XCTAssertEqual(try JobGate(directory: directory).snapshot().configuration, reduced)
        XCTAssertEqual(try gate.admit(first, sample: missing), .admitted)
        if case .admitted = try gate.admit(second, sample: missing) { XCTFail("Limit exceeded") }
        try gate.withdraw(first)
        XCTAssertEqual(try gate.admit(second, sample: missing), .admitted)
        XCTAssertThrowsError(try gate.configure(.init(maxConcurrent: 0)))
        XCTAssertEqual(try gate.snapshot().configuration, reduced)
    }

    func testNestedCommandsAreRejectedAndExitedWaiterDoesNotBlock() throws {
        let child = try process()
        let another = try process()
        let selfID = try gate.enqueue(command: "parent")
        XCTAssertEqual(try gate.admit(selfID, sample: normal), .admitted)
        XCTAssertThrowsError(try gate.enqueue(command: "nested", pid: child.processIdentifier))
        try gate.withdraw(selfID)
        _ = try gate.enqueue(command: "will-exit", pid: child.processIdentifier)
        let next = try gate.enqueue(command: "next", pid: another.processIdentifier)
        child.terminate()
        child.waitUntilExit()
        XCTAssertEqual(try gate.admit(next, sample: normal), .admitted)
    }

    func testCorruptStateDoesNotSilentlyResetReservations() throws {
        try gate.configure(.init(maxConcurrent: 1))
        try Data("broken".utf8).write(to: directory.appendingPathComponent("queue-v1.json"))
        XCTAssertThrowsError(try gate.enqueue(command: "self"))
        XCTAssertThrowsError(try gate.snapshot())
    }

    func testDesktopAndCLIShareLimitAndStaleStopCannotReleaseNewTurn() throws {
        let host = try process()
        let command = try process()
        try gate.configure(.init(maxConcurrent: 1))
        let old = try gate.enqueueTurn(session: "session", turn: "old")
        XCTAssertThrowsError(try gate.retainTurn(old, owner: host.processIdentifier))
        XCTAssertEqual(try gate.admit(old, sample: normal), .admitted)
        try gate.retainTurn(old, owner: host.processIdentifier)
        XCTAssertEqual(try gate.enqueueTurn(session: "session", turn: "old"), old)
        let cli = try gate.enqueue(command: "swift", pid: command.processIdentifier)
        if case .admitted = try gate.admit(cli, sample: normal) { XCTFail("Desktop must hold the only slot") }
        let new = try gate.enqueueTurn(session: "session", turn: "new")
        try gate.finishTurn(session: "session", turn: "old")
        XCTAssertEqual(try gate.snapshot().waiting.map(\.id), [cli, new])
        XCTAssertEqual(try gate.admit(cli, sample: normal), .admitted)
        try gate.finishAllTurns()
        XCTAssertEqual(try gate.snapshot().running.map(\.id), [cli])
        XCTAssertTrue(try gate.snapshot().waiting.isEmpty)
    }

    func testIndependentSessionsInSameHostCanRunAndAreReleasedWhenHostDies() throws {
        let host = try process()
        let session1 = try gate.enqueueTurn(session: "session1", turn: "1")
        let session2 = try gate.enqueueTurn(session: "session2", turn: "1")
        for id in [session1, session2] {
            XCTAssertEqual(try gate.admit(id, sample: normal), .admitted)
            try gate.retainTurn(id, owner: host.processIdentifier)
        }
        XCTAssertEqual(try gate.snapshot().running.map(\.pid), [host.processIdentifier, host.processIdentifier])
        try gate.touchTurn(session: "session1", turn: "1")
        try gate.finishTurn(session: "session2", turn: nil)
        XCTAssertEqual(try gate.snapshot().running.map(\.id), [session1])
        host.terminate()
        host.waitUntilExit()
        XCTAssertTrue(try gate.snapshot().running.isEmpty)
    }
}
