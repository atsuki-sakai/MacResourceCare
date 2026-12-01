import Darwin
import Foundation
import XCTest
@testable import CareCore

final class CleanupTests: XCTestCase {
    private var root: URL!
    private var localTrash: URL!
    private var brew: URL!
    private var modules: URL!
    private var backups: URL!
    private var engine: CleanupEngine!
    private var socketPath: URL { root.appendingPathComponent("dock.sock") }
    private let bottle = String(repeating: "b", count: 64) + "--sample--2.1.arm64_sequoia.bottle.tar.gz"

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString.prefix(8).description, isDirectory: true)
        localTrash = root.appendingPathComponent("test-trash", isDirectory: true)
        brew = root.appendingPathComponent("brew", isDirectory: true)
        modules = root.appendingPathComponent("modules", isDirectory: true)
        backups = root.appendingPathComponent("backups", isDirectory: true)
        for directory in [localTrash!, brew!, modules!, backups!] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        engine = makeEngine { _, _, _ in throw CocoaError(.featureUnsupported) }
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    private func makeEngine(request: @escaping @Sendable (String, String, URL) throws -> Data) -> CleanupEngine {
        let trash = localTrash!
        return CleanupEngine(brew: brew, modules: modules, socketURL: socketPath, trash: { file in
            try FileManager.default.moveItem(at: file, to: trash.appendingPathComponent(file.lastPathComponent))
        }, request: request)
    }

    @discardableResult
    private func fixture(_ folder: URL, _ name: String, _ text: String = "data", days: Int = 50) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        let old = timeval(tv_sec: Int(Date().timeIntervalSince1970) - days * 86_400, tv_usec: 0)
        XCTAssertEqual(utimes(url.path, [old, old]), 0)
        return url
    }

    private func scan(_ kind: CleanupKind) async throws -> [CleanupCandidate] {
        try await engine.scan(kinds: [kind], minimumAgeDays: 30, backupFolder: backups)
    }

    private func expectRefusal(_ candidate: CleanupCandidate) async {
        do {
            _ = try await engine.clean(candidate, minimumAgeDays: 30, backupFolder: backups)
            XCTFail("状態が一致しない候補を受け付けました")
        } catch {}
    }

    func testOnlyFinalOldBottlesAndModulesAreCandidates() async throws {
        let old = try fixture(brew, bottle)
        try fixture(brew, bottle + ".incomplete")
        try fixture(brew, String(bottle.dropFirst()))
        try fixture(brew, String(repeating: "a", count: 64) + String(bottle.dropFirst(64)), days: 1)
        let dir = modules.appendingPathComponent("ABCDE123")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let pcm = try fixture(dir, "UIKit-ABC123.pcm")
        try fixture(dir, "project.swift")
        try fixture(modules, "Foundation-ABC123.pcm")
        let candidates = try await engine.scan(kinds: [.compilerCache, .packageCache], minimumAgeDays: 30, backupFolder: nil)
        XCTAssertEqual(Set(candidates.map(\.kind)), [.compilerCache, .packageCache])
        XCTAssertEqual(candidates.count, 2)
        for candidate in candidates {
            _ = try await engine.clean(candidate, minimumAgeDays: 30, backupFolder: nil)
        }
        for file in [old, pcm] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: localTrash.appendingPathComponent(file.lastPathComponent).path))
        }
    }

    func testSubstitutionOpenHandlesAndForgedPlanCannotClean() async throws {
        let original = try fixture(brew, bottle)
        let plan = try await scan(.packageCache)
        let item = try XCTUnwrap(plan.first)
        let handle = try FileHandle(forReadingFrom: original)
        await expectRefusal(item)
        try handle.close()
        try FileManager.default.removeItem(at: original)
        let independent = try fixture(backups, "independent")
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: independent)
        await expectRefusal(item)
        await expectRefusal(.init(id: item.id, kind: .packageCache, title: item.title, bytes: item.bytes))
        XCTAssertEqual(try Data(contentsOf: independent), Data("data".utf8))
        let rescanned = try await scan(.packageCache)
        XCTAssertTrue(rescanned.isEmpty)
    }

    func testImmediateCachesRequireKnownFormatsAndDeleteOnlyAfterMatchingScan() async throws {
        let candidateFile = brew.appendingPathComponent(bottle)
        try Data([0x1f, 0x8b, 0x08, 0, 0, 0, 0, 0, 0, 0xff, 1]).write(to: candidateFile)
        let invalidFile = try fixture(brew, String(repeating: "a", count: 64) + String(bottle.dropFirst(64)), days: 0)
        let moduleDir = modules.appendingPathComponent("ABCDE123")
        try FileManager.default.createDirectory(at: moduleDir, withIntermediateDirectories: false)
        let module = try fixture(moduleDir, "UIKit-ABC123.pcm", "CPCHfixture", days: 0)
        try fixture(moduleDir, "Foundation-ABC123.pcm", "arbitrary", days: 0)
        let kinds: Set<CleanupKind> = [.packageCache, .compilerCache]

        let ordinary = try await engine.scan(kinds: kinds, minimumAgeDays: 7, backupFolder: nil)
        XCTAssertTrue(ordinary.isEmpty)
        let immediate = try await engine.scan(kinds: kinds, minimumAgeDays: 0, backupFolder: nil)
        XCTAssertEqual(Set(immediate.map(\.kind)), kinds)
        XCTAssertEqual(immediate.count, 2)

        let package = try XCTUnwrap(immediate.first { $0.kind == .packageCache })
        let handle = try FileHandle(forReadingFrom: candidateFile)
        do {
            _ = try await engine.clean(package, minimumAgeDays: 0, backupFolder: nil)
            XCTFail("使用中のファイルを削除しました")
        } catch {}
        try handle.close()
        for item in immediate {
            let result = try await engine.clean(item, minimumAgeDays: 0, backupFolder: nil)
            XCTAssertTrue(result.contains("削除"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidateFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: module.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: invalidFile.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: localTrash.path).isEmpty)

        try Data([0x1f, 0x8b, 0x08, 0, 0, 0, 0, 0, 0, 0xff, 1]).write(to: candidateFile)
        let old = timeval(tv_sec: Int(Date().timeIntervalSince1970) - 86400 * 8, tv_usec: 0)
        XCTAssertEqual(utimes(candidateFile.path, [old, old]), 0)
        let normal = try await engine.scan(kinds: [.packageCache], minimumAgeDays: 7, backupFolder: nil)
        let normalCandidate = try XCTUnwrap(normal.first)
        do {
            _ = try await engine.clean(normalCandidate, minimumAgeDays: 0, backupFolder: nil)
            XCTFail("通常の候補を即時削除に使いました")
        } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidateFile.path))
    }

    func testOnlyByteIdenticalKnownDumpsCanMoveAndNewestSurvivesRetry() async throws {
        let sql = "--\n-- PostgreSQL database dump\n--\nSELECT 'example';"
        let oldest = try fixture(backups, "old.sql", sql, days: 60)
        let middle = try fixture(backups, "middle.sql", sql, days: 45)
        let newest = try fixture(backups, "new.sql", sql, days: 1)
        try fixture(backups, "different.sql", sql.replacingOccurrences(of: "example", with: "changed"))
        try fixture(backups, "database.sqlite", sql)
        try fixture(backups, "live.sql", "SQLite format 3\u{0}sqlite-data")
        try fixture(backups, "other.sql", "SQLite format 3\u{0}sqlite-data")
        let candidates = try await scan(.databaseBackup)
        XCTAssertEqual(Set(candidates.map(\.title)), [oldest.lastPathComponent, middle.lastPathComponent])
        for item in candidates {
            _ = try await engine.clean(item, minimumAgeDays: 30, backupFolder: backups)
            await expectRefusal(item)
        }
        XCTAssertEqual(try Data(contentsOf: newest), Data(sql.utf8))
        let rescanned = try await scan(.databaseBackup)
        XCTAssertTrue(rescanned.isEmpty)
    }

    func testRetainedBackupReplacementPreventsCleanup() async throws {
        let old = try fixture(backups, "old.dump", "PGDMP-test", days: 50)
        let retained = try fixture(backups, "keep.backup", "PGDMP-test", days: 40)
        let candidates = try await scan(.databaseBackup)
        let item = try XCTUnwrap(candidates.first)
        try Data("PGDMP-evil".utf8).write(to: retained)
        await expectRefusal(item)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }

    func testLiveDatabaseHardlinksAndSymlinkedFolderAreExcluded() async throws {
        let first = try fixture(backups, "one.sql", "-- MySQL dump 8 table\n")
        let second = backups.appendingPathComponent("two.sql")
        try FileManager.default.linkItem(at: first, to: second)
        let regular = try await scan(.databaseBackup)
        XCTAssertTrue(regular.isEmpty)
        let link = root.appendingPathComponent("linked-backups")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: backups)
        do {
            _ = try await engine.scan(kinds: [.databaseBackup], minimumAgeDays: 1, backupFolder: link)
            XCTFail("フォルダのシンボリックリンクを受け付けました")
        } catch {}
    }

    func testDockerOnlyPostsForConfirmedUnusedOldRegularRecord() async throws {
        // Own a socket node in this test's private directory. All requests are intercepted.
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = socketPath.path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw XCTSkip("ソケット名が長すぎます") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
        }
        XCTAssertEqual(bound, 0)
        let socket = socketPath.path
        let id = "abcdefghijk01234567890xyz"
        let row: [String: Any] = ["ID": id, "Type": "regular", "InUse": false, "Shared": false, "Size": 1024,
                                 "CreatedAt": "2020-11-20T10:00:00Z", "LastUsedAt": "2021-11-20T11:31:04.215765Z"]
        let recent = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600))
        let unsafeRows = [["Type": "exec.cachemount"], ["InUse": true], ["Shared": true],
                          ["LastUsedAt": "2099-01-01T00:00:00Z"], ["ID": "not.a.valid.identifier"],
                          ["ID": "abcdefghijk99999999", "LastUsedAt": recent]]
        let data = try JSONSerialization.data(withJSONObject: ["BuildCache": [row] + unsafeRows.map { row.merging($0) { _, b in b } }])
        func testEngine(until: String?) -> CleanupEngine {
            makeEngine { path, method, url in
                XCTAssertEqual(path, socket)
                if method == "GET" {
                    XCTAssertEqual(url.absoluteString, "http://localhost/v1.44/system/df?type=build-cache")
                    return data
                }
                XCTAssertEqual(method, "POST")
                XCTAssertEqual(url.path, "/v1.44/build/prune")
                let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
                XCTAssertEqual(items.first { $0.name == "all" }?.value, "false")
                let filters = try XCTUnwrap(items.first { $0.name == "filters" }?.value)
                let decoded = try JSONDecoder().decode([String: [String]].self, from: Data(filters.utf8))
                let target = try XCTUnwrap(decoded["id"]?.first).dropFirst().dropLast()
                var expected = ["type": ["regular"], "private": [], "id": ["^" + target + "$"]]
                if let until { expected["until"] = [until] }
                XCTAssertEqual(decoded, expected)
                return try JSONSerialization.data(withJSONObject: ["CachesDeleted": [String(target)], "SpaceReclaimed": 1024])
            }
        }
        engine = testEngine(until: "720h")
        let items = try await scan(.dockerBuildCache)
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        _ = try await engine.clean(item, minimumAgeDays: 30, backupFolder: nil)
        // With no retention period, the cache used an hour ago is also unused and can go at once.
        engine = testEngine(until: nil)
        let immediate = try await engine.scan(kinds: [.dockerBuildCache], minimumAgeDays: 0, backupFolder: nil)
        XCTAssertEqual(Set(immediate.map(\.title)), ["Docker ビルドキャッシュ abcdefghijk0", "Docker ビルドキャッシュ abcdefghijk9"])
        for candidate in immediate { _ = try await engine.clean(candidate, minimumAgeDays: 0, backupFolder: nil) }
        let active = try JSONSerialization.data(withJSONObject: ["BuildCache": [row.merging(["InUse": true]) { _, b in b }]])
        engine = makeEngine { _, method, _ in
            XCTAssertEqual(method, "GET")
            return active
        }
        await expectRefusal(item)
    }
}
