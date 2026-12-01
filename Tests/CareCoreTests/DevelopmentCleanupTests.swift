import Darwin
import XCTest
@testable import CareCore

final class DevelopmentCleanupTests: XCTestCase {
    private var sandbox: URL!
    private var main: URL!
    private var bin: URL!
    private var engine: CleanupEngine!
    private let sample = "tracked source\n"

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        main = sandbox.appendingPathComponent("primary")
        bin = sandbox.appendingPathComponent("test-trash")
        for folder in [main!, bin!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try git(main, ["init", "-b", "main"])
        try git(main, ["config", "user.name", "Test"])
        try git(main, ["config", "user.email", "test@example.invalid"])
        try write("file.txt", sample, directory: main)
        try write(".gitignore", "ignored.txt\n/.build/\n/target/\n", directory: main)
        try write("Package.swift", "// test\n", directory: main)
        try write("Cargo.toml", "[package]\nname = \"sample\"\n", directory: main)
        try git(main, ["add", "."])
        try git(main, ["commit", "-m", "fixture"])
        engine = makeEngine(pullRequests: { _, _ in false })
    }

    private func makeEngine(pullRequests: @escaping PullRequestLookup) -> CleanupEngine {
        let trash = bin!
        return CleanupEngine(brew: sandbox, modules: sandbox, socketURL: sandbox, projectFolder: main,
            trash: { url in try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent)) },
            request: { _, _, _ in throw CocoaError(.featureUnsupported) },
            pullRequests: pullRequests, worktreeBackups: sandbox.appendingPathComponent("backups"))
    }

    /// A bare repository stands in for GitHub; the remote URL is switched to github.com after pushing.
    private func publish(_ worktree: URL, branch: String) throws {
        let remote = sandbox.appendingPathComponent("remote.git")
        if !FileManager.default.fileExists(atPath: remote.path) {
            try git(sandbox, ["init", "--bare", "-q", remote.path])
            try git(main, ["remote", "add", "origin", remote.path])
        }
        try git(main, ["config", "remote.origin.url", remote.path])
        try git(worktree, ["push", "-q", "-u", "origin", branch])
        try git(main, ["config", "remote.origin.url", "https://github.com/example/sample.git"])
    }

    override func tearDownWithError() throws {
        if let sandbox { try FileManager.default.removeItem(at: sandbox) }
    }

    @discardableResult private func git(_ directory: URL, _ arguments: [String]) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "core.hooksPath=/dev/null", "-C", directory.path] + arguments
        process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                               "LC_ALL": "C"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableRuntimeMismatch) }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    private func write(_ name: String, _ value: String, directory: URL) throws {
        try Data(value.utf8).write(to: directory.appendingPathComponent(name))
    }

    private func tree(_ name: String, branch: Bool = false) throws -> URL {
        let location = sandbox.appendingPathComponent(name)
        try git(main, ["worktree", "add"] + (branch ? ["-b", name] : ["--detach"]) + [location.path, "HEAD"])
        return location
    }

    private func backdate(_ url: URL, hours: Int = 40 * 24) throws {
        let old = timeval(tv_sec: Int(Date().timeIntervalSince1970) - hours * 3600, tv_usec: 0)
        XCTAssertEqual(utimes(url.path, [old, old]), 0)
    }

    private func age(_ tree: URL, hours: Int = 40 * 24) throws {
        let admin = URL(fileURLWithPath: try git(tree, ["rev-parse", "--absolute-git-dir"]))
        try ageDirectory(tree, hours: hours)
        try ageDirectory(admin, hours: hours)
    }

    private func ageDirectory(_ directory: URL, hours: Int = 40 * 24) throws {
        let entries = try XCTUnwrap(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
        for case let url as URL in entries { try backdate(url, hours: hours) }
        try backdate(directory, hours: hours)
    }

    private func search(_ kind: CleanupKind) async throws -> [CleanupCandidate] {
        try await engine.scan(kinds: [kind], minimumAgeDays: 30, backupFolder: nil)
    }

    private func refuse(_ item: CleanupCandidate) async {
        do {
            _ = try await engine.clean(item, minimumAgeDays: 30, backupFolder: nil)
            XCTFail("保護されるべき候補を処理しました")
        } catch {}
    }

    func testOldUnusedDetachedWorktreeCanBeRemovedAndRecreated() async throws {
        let unused = try tree("old detached")
        let commit = try git(unused, ["rev-parse", "HEAD"])
        try age(unused)
        let first = try await search(.gitWorktree)
        let item = try XCTUnwrap(first.first)
        XCTAssertEqual(first.count, 1)
        let message = try await engine.clean(item, minimumAgeDays: 30, backupFolder: nil)
        XCTAssertTrue(message.contains(commit))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unused.path))
        XCTAssertFalse(try git(main, ["worktree", "list", "--porcelain"]).contains("old detached"))
        try git(main, ["worktree", "add", "--detach", unused.path, commit])
        XCTAssertEqual(try String(contentsOf: unused.appendingPathComponent("file.txt")), sample)
        await refuse(item)
    }

    func testImmediateWorktreeRequiresThreeHoursAndIntegratedHead() async throws {
        let eligible = try tree("integrated")
        let recent = try tree("recent")
        let unmerged = try tree("unmerged")
        try git(unmerged, ["switch", "-c", "not-integrated"])
        try write("file.txt", "unique\n", directory: unmerged)
        try git(unmerged, ["commit", "-am", "local only"])
        try git(unmerged, ["switch", "--detach", "HEAD"])
        try age(eligible, hours: 4)
        try age(recent, hours: 2)
        try age(unmerged, hours: 4)
        let kinds: Set<CleanupKind> = [.gitWorktree, .mergedWorktree]
        let routine = try await engine.scan(kinds: kinds, minimumAgeDays: 7, backupFolder: nil)
        XCTAssertTrue(routine.isEmpty)
        let candidates = try await engine.scan(kinds: kinds, minimumAgeDays: 0, backupFolder: nil)
        XCTAssertEqual(candidates.map(\.title), [eligible.physicalPath])
        let item = try XCTUnwrap(candidates.first)
        _ = try await engine.clean(item, minimumAgeDays: 0, backupFolder: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: eligible.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unmerged.path))
        XCTAssertEqual(try String(contentsOf: unmerged.appendingPathComponent("file.txt")), "unique\n")
    }

    func testOnlyMergedGeneratedBranchesAreCandidatesAndRemovalKeepsTheRef() async throws {
        let codex = try tree("integrated")
        try git(codex, ["switch", "-c", "codex/finished"])
        try write("file.txt", "generated code\n", directory: codex)
        try git(codex, ["commit", "-am", "work from Codex"])
        let mergedTip = try git(codex, ["rev-parse", "HEAD"])
        try git(main, ["merge", "--no-ff", "-m", "integrated", "codex/finished"])
        let claude = try tree("switched")
        try git(claude, ["switch", "-c", "claude/finished"])
        let unmerged = try tree("unmerged")
        try git(unmerged, ["switch", "-c", "claude/unfinished"])
        try write("file.txt", "unique unmerged code", directory: unmerged)
        try git(unmerged, ["commit", "-am", "unfinished"])
        let generic = try tree("feature", branch: true)
        let draft = try tree("draft")
        try git(draft, ["switch", "-c", "codex/draft"])
        let draftAdmin = URL(fileURLWithPath: try git(draft, ["rev-parse", "--absolute-git-dir"]))
        try write("COMMIT_EDITMSG", "まだコミットしていない下書き", directory: draftAdmin)
        for tree in [codex, claude, unmerged, generic, draft] { try age(tree) }

        let candidates = try await search(.gitWorktree)
        XCTAssertEqual(Set(candidates.map { URL(fileURLWithPath: $0.title).lastPathComponent }), ["integrated", "switched"])
        let finished = try XCTUnwrap(candidates.first { $0.title.hasSuffix("/integrated") })
        _ = try await engine.clean(finished, minimumAgeDays: 30, backupFolder: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: codex.path))
        XCTAssertEqual(try git(main, ["rev-parse", "refs/heads/codex/finished"]), mergedTip)
        try git(main, ["worktree", "add", codex.path, "codex/finished"])
        XCTAssertEqual(try String(contentsOf: codex.appendingPathComponent("file.txt")), "generated code\n")

        let stale = try XCTUnwrap(candidates.first { $0.title.hasSuffix("/switched") })
        // Move only the branch identity; keep the exact same commit, old files and logged history.
        try git(claude, ["branch", "-m", "codex/same-commit"])
        let admin = URL(fileURLWithPath: try git(claude, ["rev-parse", "--absolute-git-dir"]))
        try ageDirectory(admin)
        let rescanned = try await search(.gitWorktree)
        let renamed = try XCTUnwrap(rescanned.first { $0.title.hasSuffix("/switched") })
        XCTAssertNotEqual(renamed.id, stale.id)
        await refuse(stale)
        for kept in [claude, unmerged, generic, draft] { XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path)) }
        let otherBranches = try await search(.mergedWorktree)
        XCTAssertEqual(otherBranches.map(\.title), [generic.physicalPath])
        let other = try XCTUnwrap(otherBranches.first)
        _ = try await engine.clean(other, minimumAgeDays: 30, backupFolder: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: generic.path))
        XCTAssertFalse(try git(main, ["rev-parse", "refs/heads/feature"]).isEmpty)
    }

    func testMissingBlobPreventsDeletingWorktreeCopy() async throws {
        let worktree = try tree("missing-object")
        try age(worktree)
        let initial = try await search(.gitWorktree)
        let candidate = try XCTUnwrap(initial.first)
        let oid = try git(main, ["rev-parse", "HEAD:file.txt"])
        let object = main.appendingPathComponent(".git/objects/\(oid.prefix(2))/\(oid.dropFirst(2))")
        try FileManager.default.moveItem(at: object, to: sandbox.appendingPathComponent("saved-blob"))
        let after = try await search(.gitWorktree)
        XCTAssertTrue(after.isEmpty)
        await refuse(candidate)
        XCTAssertEqual(try String(contentsOf: worktree.appendingPathComponent("file.txt")), sample)
    }

    func testProtectedWorktreesExcludedEvenWhenBackdated() async throws {
        let branch = try tree("branch", branch: true)
        let dirty = try tree("dirty")
        try write("file.txt", "uncommitted", directory: dirty)
        let untracked = try tree("untracked")
        try write("untracked.md", "keep", directory: untracked)
        let locked = try tree("locked")
        try git(main, ["worktree", "lock", locked.path])
        let hiddenChanges = try tree("hidden")
        try git(hiddenChanges, ["update-index", "--assume-unchanged", "file.txt"])
        try write("file.txt", "also keep", directory: hiddenChanges)
        let unique = try tree("unique")
        try write("file.txt", "detached history", directory: unique)
        try git(unique, ["commit", "-am", "unreachable"])
        let reflogOnly = try tree("reflog")
        try write("file.txt", "retain old detached commit", directory: reflogOnly)
        try git(reflogOnly, ["commit", "-am", "old detached"])
        try git(reflogOnly, ["reset", "--hard", "main"])
        let active = try tree("active")
        let node = active.appendingPathComponent("file.txt")
        let handle = try FileHandle(forReadingFrom: node)
        defer { try? handle.close() }
        _ = try tree("new")
        for t in [branch, dirty, untracked, locked, hiddenChanges, unique, reflogOnly, active] { try age(t) }
        let found = try await search(.gitWorktree)
        XCTAssertTrue(found.isEmpty, "\(found.map(\.title))")
    }

    func testPushedBranchWithPullRequestIsRemovedAtOnceAfterBackingUpIgnoredSettings() async throws {
        let finished = try tree("finished")
        try git(finished, ["switch", "-c", "claude/finished"])
        try write("file.txt", "work under review\n", directory: finished)
        try git(finished, ["commit", "-am", "pull request work"])
        try publish(finished, branch: "claude/finished")
        let tip = try git(finished, ["rev-parse", "HEAD"])
        try write("ignored.txt", "SECRET=local\n", directory: finished)
        let target = finished.appendingPathComponent("target/debug")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try write("build.bin", "regenerable", directory: target)
        let asked = LockedList()
        engine = makeEngine(pullRequests: { repository, branch in
            asked.append(repository + " " + branch)
            return branch == "claude/finished"
        })

        // Written just now and never integrated into main, yet finished because it is pushed with a pull request.
        let found = try await engine.scan(kinds: [.gitWorktree], minimumAgeDays: 30, backupFolder: nil)
        XCTAssertEqual(found.map(\.title), [finished.physicalPath])
        XCTAssertEqual(asked.values.first, "example/sample claude/finished")
        let message = try await engine.clean(try XCTUnwrap(found.first), minimumAgeDays: 30, backupFolder: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: finished.path))
        XCTAssertEqual(try git(main, ["rev-parse", "refs/heads/claude/finished"]), tip)
        let backups = sandbox.appendingPathComponent("backups/primary")
        let saved = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: backups.path).first)
        let copy = backups.appendingPathComponent(saved).appendingPathComponent("files/ignored.txt")
        XCTAssertEqual(try String(contentsOf: copy), "SECRET=local\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backups.appendingPathComponent(saved + "/files/target").path))
        XCTAssertTrue(message.contains(backups.appendingPathComponent(saved).path))
    }

    func testPullRequestPathRequiresPushedHeadCommittedWorkAndAPullRequest() async throws {
        let unpushed = try tree("unpushed")
        try git(unpushed, ["switch", "-c", "claude/unpushed"])
        try write("file.txt", "pushed\n", directory: unpushed)
        try git(unpushed, ["commit", "-am", "pushed"])
        try publish(unpushed, branch: "claude/unpushed")
        try write("file.txt", "local only\n", directory: unpushed)
        try git(unpushed, ["commit", "-am", "not pushed yet"])
        let untracked = try tree("untracked")
        try git(untracked, ["switch", "-c", "claude/untracked"])
        try write("file.txt", "pushed\n", directory: untracked)
        try git(untracked, ["commit", "-am", "pushed"])
        try publish(untracked, branch: "claude/untracked")
        try write("notes.md", "not committed", directory: untracked)
        let noRequest = try tree("no-request")
        try git(noRequest, ["switch", "-c", "claude/no-request"])
        try write("file.txt", "pushed without a pull request\n", directory: noRequest)
        try git(noRequest, ["commit", "-am", "pushed"])
        try publish(noRequest, branch: "claude/no-request")
        engine = makeEngine(pullRequests: { _, branch in branch != "claude/no-request" })
        let found = try await engine.scan(kinds: [.gitWorktree], minimumAgeDays: 30, backupFolder: nil)
        XCTAssertTrue(found.isEmpty, "\(found.map(\.title))")
    }

    func testWorktreeRevalidationPreservesNewIgnoredWorkAndRequiresSameRepository() async throws {
        let unused = try tree("changed")
        try age(unused)
        let available = try await search(.gitWorktree)
        let item = try XCTUnwrap(available.first)
        let withoutScope = CleanupEngine()
        do {
            _ = try await withoutScope.clean(item, minimumAgeDays: 30, backupFolder: nil)
            XCTFail("選択したリポジトリと照合されていません")
        } catch {}
        try write("ignored.txt", "protected", directory: unused)
        try age(unused)
        await refuse(item)
        XCTAssertEqual(try String(contentsOf: unused.appendingPathComponent("ignored.txt")), "protected")
    }

    func testTrackedActiveAndUnrecognisedBuildProductsPreserved() async throws {
        func artifact(_ path: String, header: [UInt8], age: Bool = true) throws -> URL {
            let url = main.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(header + [0, 0, 0, 0]).write(to: url)
            if age { try backdate(url) }
            return url
        }
        let object: [UInt8] = [0xcf, 0xfa, 0xed, 0xfe, 12, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0]
        let swift = ".build/arm64-apple-macosx/debug/Foo.build/"
        let first = try artifact(swift + "Foo.swift.o", header: object)
        let later = try artifact(swift + "Later.swift.o", header: object, age: false)
        let other = try artifact(swift + "custom.txt", header: object)
        let tracked = try artifact(swift + "Tracked.swift.o", header: object)
        try git(main, ["add", "-f", swift + tracked.lastPathComponent])
        try backdate(tracked)
        let text = try artifact(swift + "Wrong.swift.o", header: Array("ordinary content here".utf8))
        let rust = try artifact("target/debug/deps/libsample-0123456789abcdef.rmeta", header: [0x72, 0x75, 0x73, 0x74, 0] + Array(repeating: 0, count: 11))
        let handles = try await search(.projectBuildCache)
        XCTAssertEqual(Set(handles.map(\.title)), Set([first.lastPathComponent, text.lastPathComponent, rust.lastPathComponent]))
        let fake = try XCTUnwrap(handles.first(where: { $0.title == text.lastPathComponent }))
        await refuse(fake)
        let good = try XCTUnwrap(handles.first(where: { $0.title == first.lastPathComponent }))
        let held = try FileHandle(forReadingFrom: first)
        await refuse(good)
        try held.close()
        _ = try await engine.clean(good, minimumAgeDays: 30, backupFolder: nil)
        let rustCandidate = try XCTUnwrap(handles.first(where: { $0.title == rust.lastPathComponent }))
        try git(main, ["add", "-f", "target/debug/deps/" + rust.lastPathComponent])
        await refuse(rustCandidate)
        for url in [later, tracked, other, text, rust] { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: bin.appendingPathComponent(first.lastPathComponent).path))
    }
}

private final class LockedList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var values: [String] { lock.lock(); defer { lock.unlock() }; return items }
    func append(_ value: String) { lock.lock(); items.append(value); lock.unlock() }
}
