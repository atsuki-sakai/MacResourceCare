import Foundation
import XCTest
@testable import CareCore

final class CodexAgentLimitTests: XCTestCase {
    private var directory: URL!
    private var settings: URL { directory.appendingPathComponent("config.toml") }
    private var client: CodexAgentLimit!

    override func setUpWithError() throws {
        let binaries = ["/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                        "/Applications/Codex.app/Contents/Resources/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        guard let binary = binaries.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw XCTSkip("Codex app-serverを使う統合テストです。")
        }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        client = CodexAgentLimit(executable: URL(fileURLWithPath: binary), home: directory)
    }

    override func tearDownWithError() throws {
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    func testReadDoesNotCreateSettingAndExplicitApplyWritesLimit() throws {
        let initial = try client.read()
        XCTAssertNil(initial.value)
        XCTAssertFalse(FileManager.default.fileExists(atPath: settings.path))
        XCTAssertThrowsError(try client.apply(0, replacing: initial))
        XCTAssertEqual(try client.apply(2, replacing: initial).value, 2)
        XCTAssertEqual(try client.read().value, 2)
    }

    func testBothSpellingsKeepOtherSettingsAndComments() throws {
        for key in ["max_threads", "max_concurrent_threads_per_session"] {
            let before = "# user comment\nmodel = \"gpt-5.4\" # keep inline\n[agents]\n# around setting\n\(key) = 7 # user limit\n"
            try before.write(to: settings, atomically: true, encoding: .utf8)
            let state = try client.read()
            XCTAssertEqual(state.value, 7)
            XCTAssertEqual(try client.apply(3, replacing: state).value, 3)
            XCTAssertEqual(try String(contentsOf: settings), before.replacingOccurrences(of: "= 7", with: "= 3"))
        }
    }

    func testConcurrentEditAndMalformedTOMLFailClosed() throws {
        try "# original\n[agents]\nmax_threads = 2\n".write(to: settings, atomically: true, encoding: .utf8)
        let previous = try client.read()
        let edited = "[agents]\nmax_threads = 4\n"
        try edited.write(to: settings, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try client.apply(1, replacing: previous))
        XCTAssertEqual(try String(contentsOf: settings), edited)
        try "[agents".write(to: settings, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try client.read())
    }
}
