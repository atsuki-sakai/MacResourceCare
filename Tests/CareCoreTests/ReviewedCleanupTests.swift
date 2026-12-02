import XCTest
@testable import CareCore

final class ReviewedCleanupTests: XCTestCase {
    private func item(_ id: String) -> CleanupCandidate {
        CleanupCandidate(id: id, kind: .packageCache, title: "fixture", bytes: 8)
    }

    func testReviewFailureNeverInvokesCleaner() async {
        var count = 0
        do {
            try await ReviewedCleanup.run(candidates: [item("a")], approve: { _ in throw URLError(.timedOut) },
                                          clean: { _ in count += 1; return "" }, record: { _, _ in })
            XCTFail("Review failure should be returned")
        } catch { XCTAssertEqual(count, 0) }
    }

    func testUnknownApprovalRejectsEntireBatchBeforeFirstAction() async {
        var count = 0
        do {
            try await ReviewedCleanup.run(candidates: [item("a")], approve: { _ in ["a", "foreign"] },
                                          clean: { _ in count += 1; return "" }, record: { _, _ in })
            XCTFail("An invalid approval must reject the batch")
        } catch { XCTAssertEqual(count, 0) }
    }

    func testDuplicateOrOversizedSelectionsNeverReachAI() async {
        for batch in [[item("a"), item("a")], (0...ReviewedCleanup.limit).map { item(String($0)) }] {
            do {
                try await ReviewedCleanup.run(candidates: batch,
                                              approve: { _ in XCTFail("Must not submit"); return [] },
                                              clean: { _ in XCTFail("Must not clean"); return "" }, record: { _, _ in })
                XCTFail("Invalid selection should throw")
            } catch { XCTAssertTrue(error is ReviewBatchError) }
        }
    }

    func testOnlyApprovedItemsExecuteAndFailuresAreRecordedIndividually() async throws {
        var dispatched: [String] = []
        var results: [String] = []
        try await ReviewedCleanup.run(candidates: ["a", "b", "c"].map(item), approve: { _ in ["b", "c"] }, clean: { item in
            dispatched.append(item.id)
            if item.id == "b" { throw CocoaError(.fileReadNoSuchFile) }
            return "ok"
        }, record: { item, result in
            switch result {
            case .cleaned: results.append(item.id + "+")
            case .failed: results.append(item.id + "!")
            case .skipped: results.append(item.id + "-")
            }
        })
        XCTAssertEqual(dispatched, ["b", "c"])
        XCTAssertEqual(results, ["a-", "b!", "c+"])
    }

    func testCancellationDuringApprovalPreventsExecution() async {
        let job = Task {
            try await ReviewedCleanup.run(candidates: [item("a")], approve: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return ["a"]
            }, clean: { _ in XCTFail("No dispatch after cancellation"); return "" }, record: { _, _ in })
        }
        do {
            try await job.value
            XCTFail("Cancellation must propagate")
        } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testCancellationOnFinalCandidateRecordsPartialResultBeforeThrowing() async throws {
        let partial = "128件削除した後に中断"
        let job = Task {
            var recorded: [String] = []
            do {
                try await ReviewedCleanup.run(candidates: [item("a")], approve: { _ in ["a"] }, clean: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    throw CleanupError(partial)
                }, record: { _, result in
                    if case let .failed(detail) = result { recorded.append(detail) }
                })
                XCTFail("最終候補の処理でも中止を伝える必要があります")
            } catch is CancellationError {}
            return recorded
        }
        let recorded = try await job.value
        XCTAssertEqual(recorded, [partial])
    }
}
