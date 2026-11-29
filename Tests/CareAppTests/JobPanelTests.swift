import Combine
import XCTest
@testable import CareApp
@testable import CareCore

@MainActor
final class JobPanelTests: XCTestCase {
    func testPanelAndRunnerReadTheSameQueueAndLimits() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("JobPanelTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = JobGate(directory: directory)
        let id = try runner.enqueue(command: "swift")
        let panel = JobPanelModel(gate: JobGate(directory: directory))
        await panel.refresh()
        XCTAssertTrue(panel.loaded)
        XCTAssertEqual(panel.waiting.map(\.command), ["swift"])
        XCTAssertTrue(panel.running.isEmpty)

        let updated = expectation(description: "並列数が反映される")
        let listener = panel.$configuration.filter { $0.maxConcurrent == 3 }.prefix(1).sink { _ in updated.fulfill() }
        panel.binding(\.maxConcurrent).wrappedValue = 3
        await fulfillment(of: [updated], timeout: 5)
        listener.cancel()
        XCTAssertEqual(try runner.snapshot().configuration.maxConcurrent, 3)

        let available = ResourceSample(cpuPercent: 10, availableMemoryBytes: 8 << 30, freeDiskBytes: nil)
        XCTAssertEqual(try runner.admit(id, sample: available), .admitted)
        await panel.refresh()
        XCTAssertTrue(panel.waiting.isEmpty)
        XCTAssertEqual(panel.running.map(\.command), ["swift"])
        try runner.withdraw(id)
        await panel.refresh()
        XCTAssertTrue(panel.running.isEmpty)
    }
}
