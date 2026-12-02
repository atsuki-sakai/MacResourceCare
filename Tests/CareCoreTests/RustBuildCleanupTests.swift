import Darwin
import XCTest
@testable import CareCore

final class RustBuildCleanupTests: XCTestCase {
    private var sandbox: URL!
    private var main: URL!
    private var engine: CleanupEngine!
    private let fileManager = FileManager.default
    private let crate = "core_sample-0123456789abcdef"
    private let tag = "Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo.\n"

    override func setUpWithError() throws {
        sandbox = URL(fileURLWithPath: fileManager.temporaryDirectory.physicalPath).appendingPathComponent(UUID().uuidString)
        main = sandbox.appendingPathComponent("primary")
        try fileManager.createDirectory(at: main, withIntermediateDirectories: true)
        try git(main, ["init", "-b", "main"])
        try git(main, ["config", "user.name", "Fixture"])
        try git(main, ["config", "user.email", "fixture@example.invalid"])
        try write(main.appendingPathComponent(".gitignore"), "target/\n")
        try write(main.appendingPathComponent("backend/Cargo.toml"), "[workspace]\nmembers = []\n")
        try git(main, ["add", "."])
        try git(main, ["commit", "-qm", "tracked manifest"])
        engine = CleanupEngine(projectFolder: main)
    }

    override func tearDownWithError() throws {
        if let sandbox { try fileManager.removeItem(at: sandbox) }
    }

    private func git(_ tree: URL, _ args: [String]) throws {
        let result = try CommandOutput.run("/usr/bin/git", ["-c", "core.hooksPath=/dev/null", "-C", tree.path] + args)
        guard result.code == 0 else { throw CleanupError(String(decoding: result.errors, as: UTF8.self)) }
    }

    private func write(_ url: URL, _ content: String) throws { try write(url, Data(content.utf8)) }

    private func write(_ url: URL, _ data: Data) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func fixture(_ checkout: URL, _ configuration: String = "debug") throws -> URL {
        let target = checkout.appendingPathComponent("backend/target")
        let profile = target.appendingPathComponent(configuration)
        let deps = profile.appendingPathComponent("deps")
        try write(target.appendingPathComponent("CACHEDIR.TAG"), tag)
        try write(profile.appendingPathComponent(".cargo-lock"), "")
        let metadata = deps.appendingPathComponent(crate + ".d")
        try write(metadata, metadata.path + ": src/lib.rs\n")
        return deps
    }

    private func artifact(_ deps: URL, _ ext: String) throws -> URL {
        let library = ext == ".rlib" || ext == ".dylib" || ext == ".rmeta"
        let file = deps.appendingPathComponent((library ? "lib" : "") + crate + ext)
        var header = Array(repeating: UInt8(0), count: 32)
        if ext == ".rmeta" {
            header.replaceSubrange(0..<5, with: [0x72, 0x75, 0x73, 0x74, 0])
        } else if ext == ".rlib" {
            header.replaceSubrange(0..<8, with: Data("!<arch>\n".utf8))
        } else {
            header.replaceSubrange(0..<4, with: [0xcf, 0xfa, 0xed, 0xfe])
            header[12] = ext == ".dylib" ? 6 : ext.isEmpty ? 2 : 1
        }
        try write(file, Data(header))
        return file
    }

    private func scan(_ days: Int = 0) async throws -> [CleanupCandidate] {
        try await engine.scan(kinds: [.rustBuildCache], minimumAgeDays: days, backupFolder: nil)
    }

    private func assertRejected(_ candidate: CleanupCandidate) async {
        do {
            _ = try await engine.clean(candidate, minimumAgeDays: 0, backupFolder: nil)
            XCTFail("変更済みまたは使用中の成果物が削除されました")
        } catch {}
    }

    func testNestedManifestAndRegisteredWorktreeAreScannedAsSeparateBatches() async throws {
        let linked = sandbox.appendingPathComponent("linked checkout")
        try git(main, ["worktree", "add", "--detach", linked.path])
        let deps = try fixture(main), otherDeps = try fixture(linked, "release")
        let rustLibrary = try artifact(deps, ".rlib"), executable = try artifact(deps, "")
        let object = try artifact(deps, ".cargo123.rcgu.o"), dylib = try artifact(otherDeps, ".dylib")
        let metadata = try artifact(deps, ".rmeta")
        let notes = deps.appendingPathComponent("notes.txt")
        try write(notes, "手書きのメモ")
        let future = try await scan(30)
        XCTAssertTrue(future.isEmpty)
        let candidates = try await scan()
        XCTAssertEqual(candidates.count, 2)
        let first = try XCTUnwrap(candidates.first { $0.title.contains("/primary/") })
        XCTAssertTrue(first.title.contains("4件"))
        XCTAssertTrue((first.bytes ?? 0) > 0)
        let progress = RustCleanupProgressProbe()
        _ = try await engine.clean(first, minimumAgeDays: 0, backupFolder: nil) { completed, total in
            await progress.record(completed, total: total)
        }
        let updates = await progress.updates
        XCTAssertEqual(updates, ["0/4", "4/4"])
        for file in [rustLibrary, executable, object, metadata] { XCTAssertFalse(fileManager.fileExists(atPath: file.path)) }
        for file in [notes, dylib, deps.appendingPathComponent(crate + ".d")] { XCTAssertTrue(fileManager.fileExists(atPath: file.path)) }
        await assertRejected(first)
        let remaining = try await scan()
        XCTAssertEqual(remaining.map(\.id), candidates.filter { $0.id != first.id }.map(\.id))
    }

    func testChangedFilesHeldFilesAndEachCargoLockRefuseRemoval() async throws {
        let deps = try fixture(main)
        let file = try artifact(deps, ".rlib")
        let initial = try await scan()
        let item = try XCTUnwrap(initial.first)
        for name in [".cargo-lock", ".cargo-artifact-lock", ".cargo-build-lock"] {
            let lock = deps.deletingLastPathComponent().appendingPathComponent(name)
            if !fileManager.fileExists(atPath: lock.path) { try write(lock, "") }
            let fd = Darwin.open(lock.path, O_RDWR | O_EXLOCK | O_NONBLOCK)
            XCTAssertGreaterThanOrEqual(fd, 0)
            let busy = try await scan()
            XCTAssertTrue(busy.isEmpty)
            await assertRejected(item)
            close(fd)
        }
        let held = try FileHandle(forReadingFrom: file)
        let inUse = try await scan()
        XCTAssertTrue(inUse.isEmpty)
        await assertRejected(item)
        try held.close()
        try write(file, "置き換えました")
        await assertRejected(item)
        XCTAssertTrue(fileManager.fileExists(atPath: file.path))
    }

    func testRustCleanupStopsBeforeNextGroupWhenArtifactBecomesBusy() async throws {
        let deps = try fixture(main)
        let artifacts = try (0..<130).map { index in
            try artifact(deps, String(format: ".unit%03d.rcgu.o", index))
        }
        let candidates = try await scan()
        let item = try XCTUnwrap(candidates.first)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertTrue(item.title.contains("130件"))

        let progress = RustCleanupProgressProbe(fileToHold: artifacts[129])
        do {
            _ = try await engine.clean(item, minimumAgeDays: 0, backupFolder: nil) { completed, total in
                await progress.record(completed, total: total)
            }
            XCTFail("使用中の成果物を含むグループには進まない")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("128件削除した後に中断"))
        }
        let updates = await progress.updates
        let isHoldingFile = await progress.isHoldingFile
        XCTAssertEqual(updates, ["0/130", "128/130"])
        XCTAssertTrue(isHoldingFile)
        XCTAssertTrue(artifacts.prefix(128).allSatisfy { !fileManager.fileExists(atPath: $0.path) })
        XCTAssertTrue(artifacts.suffix(2).allSatisfy { fileManager.fileExists(atPath: $0.path) })
    }

    private actor RustCleanupProgressProbe {
        let fileToHold: URL?
        private var held: FileHandle?
        private(set) var updates: [String] = []

        init(fileToHold: URL? = nil) { self.fileToHold = fileToHold }

        var isHoldingFile: Bool { held != nil }

        func record(_ completed: Int, total: Int) {
            updates.append("\(completed)/\(total)")
            if completed == 128, let fileToHold { held = try? FileHandle(forReadingFrom: fileToHold) }
        }
    }

    func testIgnoreScopeMarkerManifestAndDependencyProvenanceAreRevalidated() async throws {
        let deps = try fixture(main)
        let file = try artifact(deps, ".rlib")
        let dir = deps.deletingLastPathComponent().deletingLastPathComponent()
        let damaged = deps.appendingPathComponent(crate)
        try write(damaged, "これは実行可能ファイルではありません。")
        let fake = deps.appendingPathComponent("libother-0000000000000000.rlib")
        try fileManager.copyItem(at: file, to: fake)
        let fakeMetadata = deps.appendingPathComponent("lib" + crate + ".rmeta")
        try write(fakeMetadata, String(repeating: "invalid", count: 8))
        let initial = try await scan()
        let item = try XCTUnwrap(initial.first)
        XCTAssertTrue(item.title.contains("1件"))
        try write(dir.appendingPathComponent("CACHEDIR.TAG"), "not cargo")
        await assertRejected(item)
        try write(dir.appendingPathComponent("CACHEDIR.TAG"), tag)
        try write(main.appendingPathComponent(".gitignore"), "# keep target\n")
        await assertRejected(item)
        try write(main.appendingPathComponent(".gitignore"), "target/\n")
        try git(main, ["add", "-f", "backend/target/debug/deps/" + file.lastPathComponent])
        await assertRejected(item)
        try git(main, ["rm", "--cached", "--", "backend/target/debug/deps/" + file.lastPathComponent])
        try git(main, ["rm", "--cached", "--", "backend/Cargo.toml"])
        await assertRejected(item)
        for url in [file, fake, damaged] { XCTAssertTrue(fileManager.fileExists(atPath: url.path)) }
    }

    func testNewCargoBatchSupersedesOnlyMetadataItCovers() async throws {
        try write(main.appendingPathComponent("Cargo.toml"), "[workspace]\nmembers = []\n")
        try git(main, ["add", "Cargo.toml"])
        try git(main, ["commit", "-qm", "root manifest"])
        let target = main.appendingPathComponent("target")
        let deps = target.appendingPathComponent("debug/deps")
        try write(target.appendingPathComponent("CACHEDIR.TAG"), tag)
        try write(target.appendingPathComponent("debug/.cargo-lock"), "")
        let dependency = deps.appendingPathComponent(crate + ".d")
        try write(dependency, dependency.path + ": src/lib.rs\n")
        let metadata = try artifact(deps, ".rmeta")
        let legacyOnly = deps.appendingPathComponent("liblegacy-0123456789abcdef.rmeta")
        try fileManager.copyItem(at: metadata, to: legacyOnly)
        let old = timeval(tv_sec: Int(Date().timeIntervalSince1970) - 32 * 86400, tv_usec: 0)
        XCTAssertEqual(utimes(metadata.path, [old, old]), 0)
        XCTAssertEqual(utimes(legacyOnly.path, [old, old]), 0)
        let legacy = try await engine.scan(kinds: [.projectBuildCache], minimumAgeDays: 30, backupFolder: nil)
        XCTAssertEqual(legacy.count, 2)
        let rust = try await scan(30)
        let redundant = CleanupCandidate.redundantBuildCacheIDs(in: legacy + rust)
        XCTAssertEqual(redundant, Set(legacy.filter { $0.title.hasSuffix(metadata.lastPathComponent) }.map(\.id)))
        let combined = try await engine.scan(kinds: [.projectBuildCache, .rustBuildCache], minimumAgeDays: 30, backupFolder: nil)
        XCTAssertEqual(Set(combined.map(\.id)), Set((legacy + rust).map(\.id)).subtracting(redundant))
    }

    func testActualCargoTestBinaryIsRegeneratedAfterCleanup() async throws {
        let candidates = [fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".cargo/bin/cargo").path,
                          "/opt/homebrew/bin/cargo", "/usr/local/bin/cargo"]
        guard let cargo = candidates.first(where: fileManager.isExecutableFile(atPath:)) else {
            throw XCTSkip("Cargoがインストールされていません。")
        }
        let project = main.appendingPathComponent("backend")
        try write(project.appendingPathComponent("Cargo.toml"), "[package]\nname = \"fixture\"\nversion = \"0.1.0\"\nedition = \"2021\"\n")
        try write(project.appendingPathComponent("src/lib.rs"), "#[test] fn regenerated() { assert_eq!(2+2, 4); }\n")
        try git(main, ["add", "backend"])
        try git(main, ["commit", "-qm", "fixture crate"])
        func build() throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: cargo)
            process.arguments = ["test", "--offline", "--quiet"]
            process.currentDirectoryURL = project
            process.environment = ["PATH": URL(fileURLWithPath: cargo).deletingLastPathComponent().path + ":/usr/bin:/bin",
                                   "CARGO_HOME": sandbox.appendingPathComponent("cargo-home").path,
                                   "CARGO_NET_OFFLINE": "true", "CARGO_BUILD_JOBS": "1"]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        try build()
        let first = try await scan()
        let batch = try XCTUnwrap(first.first)
        let deps = project.appendingPathComponent("target/debug/deps")
        let binaries = try fileManager.contentsOfDirectory(at: deps, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.isEmpty && $0.lastPathComponent.hasPrefix("fixture-") }
        XCTAssertFalse(binaries.isEmpty)
        _ = try await engine.clean(batch, minimumAgeDays: 0, backupFolder: nil)
        XCTAssertTrue(binaries.allSatisfy { !fileManager.fileExists(atPath: $0.path) })
        try build()
        XCTAssertTrue(binaries.allSatisfy { fileManager.fileExists(atPath: $0.path) })
    }

    func testAgeDaysAndNonCargoBoundaries() async throws {
        let deps = try fixture(main), library = try artifact(deps, ".rlib")
        let old = timeval(tv_sec: Int(Date().timeIntervalSince1970) - 32 * 86400, tv_usec: 0)
        XCTAssertEqual(utimes(library.path, [old, old]), 0)
        let candidates = try await scan(30)
        XCTAssertEqual(candidates.count, 1)
        for (kind, age) in [(CleanupKind.rustBuildCache, -1), (.rustBuildCache, 366), (.projectBuildCache, 0), (.databaseBackup, 0)] {
            do {
                _ = try await engine.scan(kinds: [kind], minimumAgeDays: age, backupFolder: nil)
                XCTFail("無効な保管期間")
            } catch {}
        }
        let path = main.appendingPathComponent("backend/target")
        let outside = sandbox.appendingPathComponent("outside")
        try fileManager.moveItem(at: path, to: outside)
        try fileManager.createSymbolicLink(at: path, withDestinationURL: outside)
        let linked = try await scan()
        XCTAssertTrue(linked.isEmpty)
        await assertRejected(try XCTUnwrap(candidates.first))
    }
}
