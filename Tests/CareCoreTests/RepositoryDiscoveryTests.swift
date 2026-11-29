import XCTest
@testable import CareCore

final class RepositoryDiscoveryTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }
        return URL(fileURLWithPath: path.physicalPath, isDirectory: true)
    }

    private func makeRepository(at directory: URL) throws {
        let metadata = directory.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: metadata.appendingPathComponent("objects"), withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: metadata.appendingPathComponent("HEAD"))
    }

    func testFindsNestedAndHiddenProjectsAndDeduplicatesOverlappingRoots() async throws {
        let root = try temporaryRoot()
        let repo = root.appendingPathComponent("開発/My Project", isDirectory: true)
        let nested = repo.appendingPathComponent("examples/nested", isDirectory: true)
        let hidden = root.appendingPathComponent(".local/src/project", isDirectory: true)
        for place in [repo, nested, hidden] { try makeRepository(at: place) }
        let discovery = RepositoryDiscovery(roots: [root, repo])
        let result = try await discovery.scan()
        XCTAssertEqual(result.repositories.map(\.path), [repo.path, nested.path, hidden.path].sorted())
        XCTAssertTrue(result.warnings.isEmpty)
    }

    func testSkipsDependencyTreesPackagesLinksAndLinkedCheckouts() async throws {
        let root = try temporaryRoot(), other = try temporaryRoot()
        try makeRepository(at: other.appendingPathComponent("outside"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: other)
        for prefix in ["node_modules/lib", "target/debug", ".worktrees/b", ".codex/worktrees/c", "Tool.app/Contents/Resources"] {
            try makeRepository(at: root.appendingPathComponent(prefix + "/repo"))
        }
        let linked = root.appendingPathComponent("linked")
        try makeRepository(at: linked.appendingPathComponent("nested"))
        try Data("gitdir: ../main/.git/worktrees/linked\n".utf8).write(to: linked.appendingPathComponent(".git"))
        let malformed = root.appendingPathComponent("empty/.git")
        try FileManager.default.createDirectory(at: malformed, withIntermediateDirectories: true)
        let result = try await RepositoryDiscovery(roots: [root, root.appendingPathComponent("alias")]).scan()
        XCTAssertTrue(result.repositories.isEmpty)
    }

    func testCancellationAndCoalescedScans() async throws {
        let root = try temporaryRoot()
        let repo = root.appendingPathComponent("project")
        try makeRepository(at: repo)
        let discovery = RepositoryDiscovery(roots: [root])
        async let first = discovery.scan()
        async let second = discovery.scan()
        let results = try await [first, second]
        XCTAssertTrue(results.allSatisfy { $0.repositories.map(\.path) == [repo.path] })
        try makeRepository(at: root.appendingPathComponent("recent"))
        let immediate = try await discovery.scan()
        XCTAssertEqual(immediate.repositories.count, 1)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await discovery.scan()
        }
        do {
            _ = try await cancelled.value
            XCTFail("キャンセルした走査が結果を返しました")
        } catch is CancellationError {}
    }

    func testReportsUnreadableFolderAndStillFindsReadableRepository() async throws {
        try XCTSkipIf(getuid() == 0)
        let root = try temporaryRoot(), restricted = root.appendingPathComponent("restricted")
        let available = root.appendingPathComponent("available")
        try makeRepository(at: available)
        try makeRepository(at: restricted.appendingPathComponent("private-project"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: restricted.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restricted.path) }
        let result = try await RepositoryDiscovery(roots: [root]).scan()
        XCTAssertEqual(result.repositories.map(\.path), [available.path])
        XCTAssertTrue(result.warnings.contains { $0.contains("1件") })
    }
}
