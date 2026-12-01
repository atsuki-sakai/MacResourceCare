import Darwin
import XCTest
@testable import CareCore

final class AITemporaryFilesTests: XCTestCase {
    private var sandbox: String!

    override func setUpWithError() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        sandbox = try XCTUnwrap(AITemporaryFiles.realPath(folder.path))
    }

    override func tearDownWithError() throws {
        if let sandbox { try FileManager.default.removeItem(atPath: sandbox) }
    }

    private func make(_ path: String, old: Bool = true) throws {
        let url = URL(fileURLWithPath: sandbox + "/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
        guard old else { return }
        // Age the file and every folder created for it, as a session that ended an hour ago would leave them.
        let then = timeval(tv_sec: Int(Date().timeIntervalSince1970) - 3_600, tv_usec: 0)
        var current = url
        while current.path.count > sandbox.count {
            XCTAssertEqual(utimes(current.path, [then, then]), 0)
            current.deleteLastPathComponent()
        }
    }

    private func files(activity: AIActivity) -> AITemporaryFiles {
        AITemporaryFiles(claudeRoot: sandbox + "/claude", codexTemporary: sandbox + "/T", codexHome: sandbox + "/codex",
                         claudeSessions: sandbox + "/sessions", graceSeconds: 600, activity: { activity })
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: sandbox + "/" + path) }

    func testOnlyEndedSessionsAndUnusedCodexFilesAreRemoved() async throws {
        let ended = "11111111-1111-1111-1111-111111111111"
        let live = "22222222-2222-2222-2222-222222222222"
        let named = "33333333-3333-3333-3333-333333333333"
        let fresh = "44444444-4444-4444-4444-444444444444"
        for session in [ended, live, named] { try make("claude/-Users-me-project/\(session)/tasks/out.txt") }
        try make("claude/-Users-me-project/\(fresh)/tasks/out.txt", old: false)
        try make("T/.com.openai.codex.AbC123")
        try make("T/.com.openai.codex.OPEN01")
        try make("T/unrelated.txt")
        try make("codex/git-x1y2z3/HEAD")
        try make("codex/plugins/cache.json")
        let activity = AIActivity(openPaths: [sandbox + "/T/.com.openai.codex.OPEN01"],
                                  commands: ["claude --resume \(named)"], liveSessionIDs: [live])
        let engine = CleanupEngine(brew: URL(fileURLWithPath: sandbox), modules: URL(fileURLWithPath: sandbox),
                                   socketURL: URL(fileURLWithPath: sandbox), trash: { _ in },
                                   request: { _, _, _ in throw CocoaError(.featureUnsupported) },
                                   aiFiles: files(activity: activity))

        let found = try await engine.scan(kinds: [.aiTemporaryFiles], minimumAgeDays: 30, backupFolder: nil)
        XCTAssertEqual(found.map(\.title), ["Claude Code の一時ファイル（セッション 11111111）", "Codex の一時ファイル 2件"])
        for candidate in found { _ = try await engine.clean(candidate, minimumAgeDays: 30, backupFolder: nil) }

        XCTAssertFalse(exists("claude/-Users-me-project/\(ended)"))
        XCTAssertFalse(exists("T/.com.openai.codex.AbC123"))
        XCTAssertFalse(exists("codex/git-x1y2z3"))
        for kept in ["claude/-Users-me-project/\(live)", "claude/-Users-me-project/\(named)",
                     "claude/-Users-me-project/\(fresh)", "T/.com.openai.codex.OPEN01", "T/unrelated.txt",
                     "codex/plugins/cache.json"] {
            XCTAssertTrue(exists(kept), kept)
        }
    }

    func testSessionThatStartsAgainBeforeRemovalIsKept() throws {
        let session = "55555555-5555-5555-5555-555555555555"
        try make("claude/project/\(session)/scratchpad/notes.txt")
        let batch = try XCTUnwrap(files(activity: AIActivity(openPaths: [], commands: [], liveSessionIDs: [])).scan().first)
        let resumed = files(activity: AIActivity(openPaths: [], commands: [], liveSessionIDs: [session]))
        XCTAssertThrowsError(try resumed.remove(batch))
        XCTAssertTrue(exists("claude/project/\(session)/scratchpad/notes.txt"))
    }
}
