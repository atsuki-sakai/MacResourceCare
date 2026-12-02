import Darwin
import Foundation

struct RustBuildBatch: Sendable {
    let checkout: URL
    let manifest: URL
    let profile: URL
    let files: [FileRecord]

    var title: String { "\(profile.path)/deps（\(files.count)件）" }
    var bytes: Int64 { files.reduce(0) { $0 + $1.allocatedBytes } }
    var key: String {
        ([checkout.path, manifest.path, profile.path] + files.map { $0.url.lastPathComponent + "|" + $0.stamp.key })
            .joined(separator: "\0")
    }
}

private enum RustArtifact {
    case library, executable, object, dylib, metadata

    static func identify(_ name: String) -> (kind: Self, crate: String)? {
        // A rustc crate identity is an ASCII crate name followed by its 64-bit hex disambiguator.
        let crate: Substring
        let kind: Self
        if name.hasPrefix("lib"), name.hasSuffix(".rmeta") {
            kind = .metadata
            crate = name.dropFirst(3).dropLast(6)
        } else if name.hasPrefix("lib"), name.hasSuffix(".rlib") || name.hasSuffix(".dylib") {
            kind = name.hasSuffix(".rlib") ? .library : .dylib
            crate = name.dropFirst(3).dropLast(kind == .library ? 5 : 6)
        } else if name.hasSuffix(".rcgu.o"), let dot = name.firstIndex(of: ".") {
            let unit = name[dot...].dropFirst().dropLast(7)
            guard !unit.isEmpty, unit.utf8.allSatisfy({ asciiName($0) || $0 == 46 || $0 == 45 }) else { return nil }
            kind = .object
            crate = name[..<dot]
        } else {
            kind = .executable
            crate = name[...]
        }
        let parts = crate.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[0].utf8.allSatisfy(asciiName),
              parts[1].utf8.count == 16, parts[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        return (kind, String(crate))
    }

    private static func asciiName(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 95
    }

    func matches(_ handle: FileHandle) throws -> Bool {
        guard let header = try handle.read(upToCount: 16), header.count == 16 else { return false }
        if self == .library { return header.starts(with: Data("!<arch>\n".utf8)) }
        if self == .metadata { return header.starts(with: [0x72, 0x75, 0x73, 0x74, 0x00]) }
        let type: UInt8 = self == .object ? 1 : self == .executable ? 2 : 6
        return header.starts(with: [0xcf, 0xfa, 0xed, 0xfe]) && header.suffix(4).elementsEqual([type, 0, 0, 0])
    }
}

// Uses the same flock namespace as Cargo. Keep every handle alive until all unlinks finish.
private struct CargoLocks {
    private let handles: [FileHandle]
    private static let names = [".cargo-artifact-lock", ".cargo-build-lock", ".cargo-lock"]

    init?(_ profile: URL, forRemoval: Bool) {
        let target = profile.deletingLastPathComponent()
        var present = Set<URL>()
        for parent in [target, profile] {
            for name in Self.names {
                let url = parent.appendingPathComponent(name)
                var info = stat()
                if lstat(url.path, &info) == 0 {
                    guard Self.valid(info) else { return nil }
                    present.insert(url)
                } else if errno != ENOENT { return nil }
            }
        }
        guard present.contains(where: { $0.deletingLastPathComponent().path == profile.path }) else { return nil }
        // A newer Cargo may create its modern profile locks during cleanup of an older build.
        // Reserve those names during removal, using the same persistent empty lock files as Cargo.
        let required = forRemoval ? present.union(Self.names.map { profile.appendingPathComponent($0) }) : present
        var opened: [FileHandle] = []
        let existing = present.sorted { $0.path < $1.path }
        let missing = required.subtracting(present).sorted { $0.path < $1.path }
        for url in existing + missing {
            let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | O_EXLOCK
            let fd = Darwin.open(url.physicalPath, flags | (present.contains(url) ? 0 : O_CREAT), mode_t(0o600))
            guard fd >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat(), path = stat()
            guard fstat(fd, &info) == 0, Self.valid(info), lstat(url.path, &path) == 0,
                  path.st_dev == info.st_dev, path.st_ino == info.st_ino else { return nil }
            opened.append(handle)
        }
        handles = opened
    }

    private static func valid(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid() && info.st_nlink == 1 && info.st_size == 0
    }
}

extension DevelopmentCleanup {
    private func cargoManifests(in checkout: URL) throws -> [URL] {
        let listing = try git(checkout, ["ls-files", "--stage", "-z", "--", ":(glob)**/Cargo.toml"])
        guard listing.code == 0 else { throw CleanupError("GitでCargo.tomlの追跡状態を確認できませんでした。") }
        return listing.data.split(separator: 0).compactMap { record in
            guard let tab = record.firstIndex(of: 9),
                  let path = String(data: record[record.index(after: tab)...], encoding: .utf8),
                  !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            let fields = record[..<tab].split(separator: 32)
            guard fields.count == 3, fields[2].elementsEqual("0".utf8),
                  fields[0].elementsEqual("100644".utf8) || fields[0].elementsEqual("100755".utf8) else { return nil }
            let file = checkout.appendingPathComponent(path)
            guard FileRecord(file) != nil else { return nil }
            return file
        }
    }

    func rustBatches(cutoff: Int) throws -> [RustBuildBatch] {
        var batches: [RustBuildBatch] = []
        for tree in try cargoCheckouts() {
            for manifest in try cargoManifests(in: tree) {
                let target = manifest.deletingLastPathComponent().appendingPathComponent("target", isDirectory: true)
                guard try isCargoTarget(target, checkout: tree) else { continue }
                for name in ["debug", "release"] {
                    try Task.checkCancellation()
                    let profile = target.appendingPathComponent(name, isDirectory: true)
                    let deps = profile.appendingPathComponent("deps", isDirectory: true)
                    // Scanning only probes the Cargo locks. Builds can start while the preview is being prepared.
                    guard CleanupEngine.safeDirectory(deps), CargoLocks(profile, forRemoval: false) != nil,
                          try dependenciesAreIdle(deps) else { continue }
                    let files = try rustFiles(in: deps, tree: tree, cutoff: cutoff)
                    if !files.isEmpty {
                        batches.append(RustBuildBatch(checkout: tree, manifest: manifest, profile: profile, files: files))
                    }
                }
            }
        }
        return batches
    }

    private func isCargoTarget(_ target: URL, checkout: URL) throws -> Bool {
        guard CleanupEngine.safeDirectory(target),
              try gitPath(target.deletingLastPathComponent(), ["rev-parse", "--show-toplevel"]) == checkout.path,
              let tag = FileRecord(target.appendingPathComponent("CACHEDIR.TAG")),
              let handle = try? tag.openLocked(exclusive: false) else { return false }
        defer { try? handle.close() }
        let signature = "Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by cargo."
        guard try handle.read(upToCount: signature.utf8.count) == Data(signature.utf8),
              target.path.hasPrefix(checkout.path + "/") else { return false }
        let relative = String(target.path.dropFirst(checkout.path.count + 1))
        // A fully ignored, untracked parent protects every descendant. Literal pathspecs matter for names like [web].
        let ignored = try git(checkout, ["check-ignore", "-q", "--", "./" + relative + "/"])
        guard ignored.code == 0 else { return false }
        let tracked = try git(checkout, ["--literal-pathspecs", "ls-files", "-z", "--", relative])
        return tracked.code == 0 && tracked.data.isEmpty
    }

    private func hasDepInfo(_ crate: String, in deps: URL) throws -> Bool {
        let path = deps.appendingPathComponent(crate + ".d")
        guard let record = FileRecord(path), let handle = try? record.openLocked(exclusive: false) else { return false }
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 8192) ?? Data()
        let target = path.physicalPath
        return [target, target.replacingOccurrences(of: " ", with: "\\ "), path.path].contains {
            prefix.starts(with: Data(($0 + ": ").utf8))
        }
    }

    private func rustFiles(in deps: URL, tree: URL, cutoff: Int) throws -> [FileRecord] {
        var base = stat()
        guard lstat(tree.path, &base) == 0 else { throw CleanupError.changed }
        let profile = deps.deletingLastPathComponent()
        for directory in [deps, profile, profile.deletingLastPathComponent()] {
            var info = stat()
            guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid(), info.st_dev == base.st_dev else { return [] }
        }
        let urls = try FileManager.default.contentsOfDirectory(at: deps, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        var depInfo: [String: Bool] = [:]
        var files: [FileRecord] = []
        for url in urls {
            try Task.checkCancellation()
            guard let artifact = RustArtifact.identify(url.lastPathComponent), let file = FileRecord(url),
                  file.stamp.device == base.st_dev, file.old(before: cutoff, checkAccess: false) else { continue }
            if depInfo[artifact.crate] == nil { depInfo[artifact.crate] = try hasDepInfo(artifact.crate, in: deps) }
            guard depInfo[artifact.crate] == true, let handle = try? file.openLocked(exclusive: false) else { continue }
            defer { try? handle.close() }
            if try artifact.kind.matches(handle) { files.append(file) }
        }
        guard !files.isEmpty else { return [] }
        let byPath = Dictionary(uniqueKeysWithValues: files.map { (String($0.url.path.dropFirst(tree.path.count + 1)), $0) })
        let paths = byPath.keys.map { "./" + $0 }.joined(separator: "\0") + "\0"
        let ignored = try git(tree, ["check-ignore", "-z", "--stdin"], input: Data(paths.utf8))
        guard ignored.code == 0 || ignored.code == 1 else { throw CleanupError.changed }
        return ignored.data.split(separator: 0).compactMap {
            let path = String(decoding: $0, as: UTF8.self)
            return byPath[path.hasPrefix("./") ? String(path.dropFirst(2)) : path]
        }.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
    }

    func removeRustBatch(_ batch: RustBuildBatch, cutoff: Int,
                         onProgress: CleanupProgressHandler? = nil) async throws -> String {
        let checkout = batch.checkout, profile = batch.profile
        let target = batch.manifest.deletingLastPathComponent().appendingPathComponent("target", isDirectory: true)
        let deps = profile.appendingPathComponent("deps", isDirectory: true)
        guard try cargoCheckouts().contains(where: { $0.path == checkout.path }),
              try cargoManifests(in: checkout).contains(where: { $0.path == batch.manifest.path }),
              ["debug", "release"].contains(profile.lastPathComponent), profile.deletingLastPathComponent().path == target.path,
              try isCargoTarget(target, checkout: checkout), CleanupEngine.safeDirectory(deps),
              let locks = CargoLocks(profile, forRemoval: true) else { throw CleanupError.changed }
        defer { withExtendedLifetime(locks) {} }
        var directoryIdentity = stat()
        guard lstat(deps.physicalPath, &directoryIdentity) == 0,
              directoryIdentity.st_mode & S_IFMT == S_IFDIR else { throw CleanupError.changed }

        // Rebuild the allowlist under Cargo's locks. New files are never silently added to an approved batch.
        let fresh = try rustFiles(in: deps, tree: checkout, cutoff: cutoff)
        let current = Dictionary(uniqueKeysWithValues: fresh.map { ($0.url.path, $0.stamp) })
        guard !batch.files.isEmpty, batch.files.allSatisfy({ current[$0.url.path] == $0.stamp }),
              try isCargoTarget(target, checkout: checkout) else { throw CleanupError.changed }
        return try await unlinkRustFiles(batch.files, in: deps, directoryIdentity: directoryIdentity,
                                        onProgress: onProgress)
    }

    private func dependenciesAreIdle(_ deps: URL) throws -> Bool {
        // Keep warnings visible despite -t so a failed inspection cannot authorize deletion.
        let usage = try CommandOutput.run("/usr/sbin/lsof", ["-nP", "-t", "+w", "+d", deps.path])
        return usage.code == 1 && usage.data.isEmpty && usage.errors.isEmpty
    }

    private func unlinkRustFiles(_ files: [FileRecord], in deps: URL, directoryIdentity: stat,
                                 onProgress: CleanupProgressHandler?) async throws -> String {
        let filesPerCheck = 128
        var removed = 0
        var bytes: Int64 = 0
        do {
            for start in stride(from: 0, to: files.count, by: filesPerCheck) {
                await onProgress?(removed, files.count)
                try Task.checkCancellation()
                // Probe the directory before opening our own descriptor so lsof can detect other users.
                guard try dependenciesAreIdle(deps) else { throw CleanupError.changed }
                let directory = Darwin.open(deps.physicalPath, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard directory >= 0 else { throw CleanupError.changed }
                defer { close(directory) }
                var directoryInfo = stat()
                guard fstat(directory, &directoryInfo) == 0,
                      directoryInfo.st_dev == directoryIdentity.st_dev,
                      directoryInfo.st_ino == directoryIdentity.st_ino else { throw CleanupError.changed }

                let end = min(start + filesPerCheck, files.count)
                for file in files[start..<end] {
                    try Task.checkCancellation()
                    let name = file.url.lastPathComponent
                    let handle = try file.openLocked(exclusive: true)
                    defer { try? handle.close() }
                    var info = stat()
                    guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                          info.st_uid == getuid(), info.st_nlink == 1, Stamp(info) == file.stamp,
                          unlinkat(directory, name, 0) == 0 else { throw CleanupError.changed }
                    removed += 1
                    bytes += file.allocatedBytes
                }
            }
        } catch {
            guard removed > 0 else { throw error }
            throw CleanupError("Rustビルド成果物を\(removed)件削除した後に中断しました。残りは再検索してください。")
        }
        await onProgress?(removed, files.count)
        return "Rustビルド成果物を\(removed)件削除しました（割当容量 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))）。"
    }
}
