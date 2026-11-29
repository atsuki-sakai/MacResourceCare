import XCTest
@testable import CareCore

final class AIReviewerTests: XCTestCase {
    private func request() throws -> ReviewRequest {
        try ReviewRequest([(id: "/Users/person/private.backup.sql", category: "databaseBackup", bytes: 1048576),
                           (id: "private-company-name", category: "packageCache", bytes: nil)])
    }

    func testPromptHidesOriginalIdentifiersAndReplyCanOnlySelectKnownTokens() throws {
        let request = try request()
        let sent = String(decoding: request.prompt, as: UTF8.self)
        XCTAssertFalse(sent.contains("/Users"))
        XCTAssertFalse(sent.contains("private"))
        XCTAssertEqual(try request.parse(Data(#"{"approved":["c1"]}"#.utf8)), ["/Users/person/private.backup.sql"])
        XCTAssertEqual(try request.parse(Data(#"{"approved":[]}"#.utf8)), [])
        for invalid in [#"{"approved":["c3"]}"#, #"{"approved":["c1","c1"]}"#, #"{"approved":["c1"],"path":"x"}"#,
                        #"{"approved":[],"approved":["c1"]}"#, #"{"approved":[1]}"#, #"["c1"]"#, "plaintext"] {
            XCTAssertThrowsError(try request.parse(Data(invalid.utf8)))
        }
    }

    func testDevelopmentCandidatesUseOnlyAnonymousTokensAndKnownKinds() throws {
        let request = try ReviewRequest([(id: "/fixture/private-linked-tree", category: "gitWorktree", bytes: nil),
                                         (id: "/fixture/private-build.o", category: "projectBuildCache", bytes: 1024),
                                         (id: "/fixture/official-image", category: "dockerImage", bytes: 4096)])
        XCTAssertFalse(String(decoding: request.prompt, as: UTF8.self).contains("/fixture/"))
        XCTAssertEqual(try request.parse(Data(#"{"approved":["c2","c1","c3"]}"#.utf8)),
                       ["/fixture/private-linked-tree", "/fixture/private-build.o", "/fixture/official-image"])
        XCTAssertThrowsError(try ReviewRequest([(id: "other", category: "customShell", bytes: nil)]))
    }

    private func fixture(_ body: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("review-cli")
        try Data(("#!/bin/sh\nset -eu\n" + body).utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    func testCodexUsesChatGPTStatusAndLetsOnlyValidatedIDsThrough() async throws {
        let file = try fixture(#"""
        if [ "$1" = login ]; then echo 'Logged in using ChatGPT' >&2; exit; fi
        test -z "${OPENAI_API_KEY:-}"
        if /bin/cat "${0%/*}/AGENTS.md" >/dev/null 2>&1; then exit 3; fi
        out=''
        while [ "$#" -gt 0 ]; do
          if [ "$1" = --output-last-message ]; then shift; out="$1"; fi
          shift
        done
        cat >/dev/null
        printf '%s' '{"approved":["c2"]}' > "$out"
        """#)
        let globalInstructions = file.deletingLastPathComponent().appendingPathComponent("AGENTS.md")
        try Data("Private instructions".utf8).write(to: globalInstructions)
        let result = try await AIReviewer(executable: file).review(request(), provider: .codex)
        XCTAssertEqual(result, ["private-company-name"])
    }

    func testClaudeChecksSubscriptionAndUsesToolsDisabled() async throws {
        let file = try fixture(#"""
        case " $* " in
         *' auth status --json '*) echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty"}';exit;;
        esac
        test -z "${ANTHROPIC_API_KEY:-}"
        checked=no
        while [ "$#" -gt 0 ]; do
          if [ "$1" = --tools ]; then shift; test -z "$1"; checked=yes; fi
          shift
        done
        test "$checked" = yes
        cat >/dev/null
        echo '{"type":"result","subtype":"success","is_error":false,"result":"{\"approved\":[\"c1\"]}"}'
        """#)
        let result = try await AIReviewer(executable: file).review(request(), provider: .claude)
        XCTAssertEqual(result, ["/Users/person/private.backup.sql"])
    }

    func testAPIKeyLoginPreventsModelInvocation() async throws {
        let file = try fixture(#"""
        if [ "$1" = login ]; then echo 'Logged in using an API key';exit;fi
        case " $* " in *' auth status --json '*) echo '{"loggedIn":true,"authMethod":"api_key","apiProvider":"firstParty"}';exit;;esac
        touch "${0%/*}/unexpected"
        """#)
        for provider in AIProvider.allCases {
            do { _ = try await AIReviewer(executable: file).review(request(), provider: provider); XCTFail("Unexpected approval") }
            catch { XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().appendingPathComponent("unexpected").path)) }
        }
    }

    func testTimeoutDoesNotReturnApproval() async throws {
        let file = try fixture(#"if [ "$1" = login ]; then echo 'Logged in using ChatGPT'; exit; fi; exec /bin/sleep 10"#)
        do { _ = try await AIReviewer(executable: file, timeout: 0.3).review(request(), provider: .codex); XCTFail("Unexpected approval") }
        catch { XCTAssertTrue(error.localizedDescription.contains("時間内")) }
    }
}
