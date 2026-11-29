import XCTest
@testable import CareApp

final class TerminalJobTests: XCTestCase {
    func testShortcutIsIdempotentAndPreservesExistingFilesAndLinkedDirectories() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let runner = root.appendingPathComponent("runner")
        XCTAssertTrue(fm.createFile(atPath: runner.path, contents: Data(), attributes: [.posixPermissions: 0o700]))
        let shortcut = try TerminalJob.installShortcut(home: root, runner: runner)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: shortcut.path), runner.path)
        XCTAssertEqual(try TerminalJob.installShortcut(home: root, runner: runner), shortcut)
        try fm.removeItem(at: shortcut)
        let existing = Data("existing".utf8)
        try existing.write(to: shortcut)
        XCTAssertThrowsError(try TerminalJob.installShortcut(home: root, runner: runner))
        XCTAssertEqual(try Data(contentsOf: shortcut), existing)

        let bin = shortcut.deletingLastPathComponent()
        try fm.removeItem(at: bin)
        let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: bin, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try TerminalJob.installShortcut(home: root, runner: runner))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: elsewhere.path), [])
    }

    func testLaunchQuotesPathsKeepsWorkingDirectoryAndRemovesTemporaryScript() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("quote' \(UUID())")
        let working = root.appendingPathComponent("module's (cache) & docs")
        try fm.createDirectory(at: working, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let runner = root.appendingPathComponent("care 'run")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$@\" > result\n".utf8).write(to: runner)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runner.path)

        let script = try TerminalJob.createCommand(in: root, runner: runner, workingDirectory: working, provider: .claude)
        XCTAssertEqual((try fm.attributesOfItem(atPath: script.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let process = Process()
        process.executableURL = script
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(try String(contentsOf: working.appendingPathComponent("result")), "--\nclaude\n")
        XCTAssertFalse(fm.fileExists(atPath: script.deletingLastPathComponent().path))
    }
}
