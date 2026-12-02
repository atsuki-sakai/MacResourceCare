import Foundation

public enum ReviewBatchError: LocalizedError {
    case invalidSelection
    public var errorDescription: String? { "AIの応答と今回の候補が一致しないため、処理を中止しました。" }
}

public enum CleanupOutcome: Sendable {
    case cleaned(String)
    case skipped
    case failed(String)
}

public struct ReviewedCleanup: Sendable {
    public static let limit = 12

    /// Review the whole selection before dispatching any filesystem operation.
    public static func run(
        candidates: [CleanupCandidate],
        approve: ([CleanupCandidate]) async throws -> Set<String>,
        shouldContinue: () throws -> Bool = { true },
        clean: (CleanupCandidate) async throws -> String,
        record: (CleanupCandidate, CleanupOutcome) async -> Void
    ) async throws {
        if candidates.isEmpty { return }
        let ids = Set(candidates.map(\.id))
        guard candidates.count <= limit, ids.count == candidates.count else {
            throw ReviewBatchError.invalidSelection
        }
        try Task.checkCancellation()
        let approved = try await approve(candidates)
        try Task.checkCancellation()
        guard approved.isSubset(of: ids) else { throw ReviewBatchError.invalidSelection }
        for candidate in candidates {
            try Task.checkCancellation()
            guard try shouldContinue() else { return }
            guard approved.contains(candidate.id) else {
                await record(candidate, .skipped)
                continue
            }
            do {
                let result = try await clean(candidate)
                await record(candidate, .cleaned(result))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                await record(candidate, .failed(error.localizedDescription))
            }
        }
        try Task.checkCancellation()
    }
}
