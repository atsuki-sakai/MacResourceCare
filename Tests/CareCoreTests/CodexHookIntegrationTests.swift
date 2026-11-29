import Foundation
import XCTest
@testable import CareCore

final class CodexHookIntegrationTests: XCTestCase {
    private func fixture() throws -> (CodexHookIntegration, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let helpers = root.appendingPathComponent("App's Helpers")
        let home = root.appendingPathComponent("codex")
        for directory in [helpers, home] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let binary = helpers.appendingPathComponent("care-codex-hook")
        XCTAssertTrue(FileManager.default.createFile(atPath: binary.path, contents: Data(), attributes: [.posixPermissions: 0o700]))
        return (.init(helpers: helpers, codexHome: home), home.appendingPathComponent("hooks.json"))
    }

    func testEnablingTwiceAndDisablingPreservesOtherHooks() throws {
        let (integration, file) = try fixture()
        let original = #"{"description":"existing","hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo existing"}]}],"SessionStart":[]}}"#
        try Data(original.utf8).write(to: file)
        try integration.update(true)
        XCTAssertTrue(try integration.isInstalled())
        let enabled = try Data(contentsOf: file)
        try integration.update(true)
        XCTAssertEqual(try Data(contentsOf: file), enabled)
        try integration.update(false)
        XCTAssertFalse(try integration.isInstalled())
        let restored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary)
        XCTAssertEqual(restored, try JSONSerialization.jsonObject(with: Data(original.utf8)) as? NSDictionary)
    }

    func testInvalidExistingJSONIsPreserved() throws {
        let (integration, file) = try fixture()
        let data = Data("invalid config".utf8)
        try data.write(to: file)
        XCTAssertThrowsError(try integration.update(true))
        XCTAssertEqual(try Data(contentsOf: file), data)
    }
}
