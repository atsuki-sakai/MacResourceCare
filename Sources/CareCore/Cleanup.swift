import CryptoKit
import Darwin
import Foundation

public enum CleanupKind: String, CaseIterable, Codable, Sendable {
    case rustBuildCache
    case mergedWorktree
    case packageCache, compilerCache, dockerBuildCache, databaseBackup, gitWorktree, projectBuildCache, dockerImage
    case aiTemporaryFiles
}

/// Reports the number of files deleted in a cleanup candidate that contains a group of files.
public typealias CleanupProgressHandler = @Sendable (_ completed: Int, _ total: Int) async -> Void

public struct CleanupCandidate: Identifiable, Sendable {
    public let id: String
    public let kind: CleanupKind
    public let title: String
    public let bytes: Int64?
    fileprivate let source: Source?

    public init(id: String, kind: CleanupKind, title: String, bytes: Int64?) {
        self.id = id; self.kind = kind; self.title = title; self.bytes = bytes
        source = nil
    }

    fileprivate init(kind: CleanupKind, title: String, bytes: Int64?, source: Source, key: String) {
        id = SHA256.hash(data: Data((kind.rawValue + "|" + key).utf8))
            .map { String(format: "%02x", $0) }.joined()
        self.kind = kind; self.title = title; self.bytes = bytes; self.source = source
    }

    /// Files on a different volume do not contribute to the goal measured at the home directory.
    /// Docker reports its own storage usage; the caller measures actual host space after the operation.
    public var contributesToHomeDisk: Bool {
        let device: dev_t
        switch source {
        case .file(let file, _, _):
            device = file.stamp.device
        case .rust(let batch):
            guard let file = batch.files.first else { return false }
            device = file.stamp.device
        case .worktree(let tree):
            var info = stat()
            guard lstat(tree.url.physicalPath, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
            device = info.st_dev
        case .ai(let batch):
            guard let entry = batch.entries.first else { return false }
            device = entry.stamp.device
        case .docker, .image, nil:
            return true
        }
        var home = stat()
        return fstatat(AT_FDCWD, FileManager.default.homeDirectoryForCurrentUser.path, &home, 0) == 0 && device == home.st_dev
    }

    public static func redundantBuildCacheIDs(in candidates: [Self]) -> Set<String> {
        guard candidates.contains(where: { $0.kind == .projectBuildCache }) else { return [] }
        let rustPaths = Set(candidates.flatMap { candidate -> [String] in
            guard case .rust(let batch) = candidate.source else { return [] }
            return batch.files.map { $0.url.physicalPath }
        })
        return Set(candidates.compactMap { candidate in
            guard candidate.kind == .projectBuildCache, case .file(let file, _, _) = candidate.source,
                  rustPaths.contains(file.url.physicalPath) else { return nil }
            return candidate.id
        })
    }
}

private enum Source: Sendable {
    case rust(RustBuildBatch)
    case file(FileRecord, keeper: FileRecord?, direct: Bool)
    case docker(Socket, String)
    case image(Socket, DockerImageCopy)
    case worktree(DevelopmentWorktree)
    case ai(AITemporaryBatch)
}

struct CleanupError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
    static var changed: Self { Self("候補の状態が変わったか、使用中です。再スキャンしてください。") }
}

struct Stamp: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: Int64
    let modified: Int
    let modifiedNS: Int
    let changed: Int
    let changedNS: Int

    init(_ info: stat) {
        device = info.st_dev; inode = info.st_ino; size = info.st_size
        modified = info.st_mtimespec.tv_sec; modifiedNS = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec; changedNS = info.st_ctimespec.tv_nsec
    }

    var key: String { "\(device)|\(inode)|\(size)|\(modified)|\(modifiedNS)|\(changed)|\(changedNS)" }
}

extension URL {
    // Foundation may enumerate /var or /tmp using its /private spelling.
    // Expand only these system aliases. All other symbolic links fail the identity check.
    var physicalPath: String {
        if path == "/var" || path.hasPrefix("/var/") || path == "/tmp" || path.hasPrefix("/tmp/") {
            return "/private" + path
        }
        return path
    }

    var hasLinkFreePath: Bool {
        guard isFileURL, let resolved = Darwin.realpath(physicalPath, nil) else { return false }
        defer { free(resolved) }
        return String(cString: resolved) == physicalPath
    }
}

struct FileRecord: Sendable {
    let url: URL
    let stamp: Stamp
    let allocatedBytes: Int64
    let accessed: Int

    init?(_ url: URL) {
        guard url.hasLinkFreePath else { return nil }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_flags & UInt32(SF_DATALESS) == 0,
              info.st_size > 0 else { return nil }
        self.url = url; stamp = Stamp(info); accessed = info.st_atimespec.tv_sec
        allocatedBytes = info.st_blocks * 512
    }

    func old(before cutoff: Int, checkAccess: Bool) -> Bool {
        stamp.modified <= cutoff && (!checkAccess || accessed <= cutoff)
    }

    func openLocked(exclusive: Bool) throws -> FileHandle {
        let descriptor = Darwin.open(url.physicalPath, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC
                                     | (exclusive ? O_EXLOCK : O_SHLOCK))
        guard descriptor >= 0 else { throw CleanupError.changed }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, Stamp(info) == stamp else { throw CleanupError.changed }
        return handle
    }

    // macOS reports processes with an open descriptor or a mapped file.
    // Call before opening our inspection descriptors. A full buffer also means busy.
    var isIdle: Bool {
        var matches = [pid_t](repeating: 0, count: 16)
        return matches.withUnsafeMutableBytes { buffer in
            proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, url.path, UInt32(PROC_LISTPIDSPATH_EXCLUDE_EVTONLY),
                              buffer.baseAddress, Int32(buffer.count)) == 0
        }
    }
}

private struct Socket: Equatable, Sendable {
    let path: String
    let inode: ino_t
    let device: dev_t
}

public struct CleanupEngine: Sendable {
    private let brew: URL
    private let modules: URL
    private let socketURL: URL
    private let projectFolder: URL?
    private let trash: @Sendable (URL) throws -> Void
    private let request: @Sendable (String, String, URL) throws -> Data
    private let pullRequests: PullRequestLookup
    private let worktreeBackups: URL
    private let aiFiles: AITemporaryFiles

    public init(projectFolder: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.init(brew: home.appendingPathComponent("Library/Caches/Homebrew/downloads"),
                  modules: home.appendingPathComponent("Library/Developer/Xcode/DerivedData/ModuleCache.noindex"),
                  socketURL: home.appendingPathComponent(".docker/run/docker.sock"), projectFolder: projectFolder,
                  trash: { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) },
                  request: { try Self.curl(socket: $0, method: $1, url: $2) })
    }

    internal init(brew: URL, modules: URL, socketURL: URL, projectFolder: URL? = nil,
                  trash: @escaping @Sendable (URL) throws -> Void,
                  request: @escaping @Sendable (String, String, URL) throws -> Data,
                  pullRequests: @escaping PullRequestLookup = GitHubPullRequests.lookup,
                  worktreeBackups: URL = GitHubPullRequests.defaultBackupRoot,
                  aiFiles: AITemporaryFiles = .standard) {
        self.brew = brew; self.modules = modules; self.socketURL = socketURL; self.projectFolder = projectFolder
        self.trash = trash; self.request = request
        self.pullRequests = pullRequests; self.worktreeBackups = worktreeBackups; self.aiFiles = aiFiles
    }

    private func worktrees(_ kind: CleanupKind, minimumAgeDays: Int) throws -> DevelopmentCleanup {
        try DevelopmentCleanup(projectFolder, otherMergedBranches: kind == .mergedWorktree,
                               requireMergedDetached: minimumAgeDays == 0, pullRequests: pullRequests,
                               backupRoot: worktreeBackups)
    }

    public func scan(kinds: Set<CleanupKind>, minimumAgeDays: Int, backupFolder: URL?) async throws -> [CleanupCandidate] {
        let now = Int(Date().timeIntervalSince1970)
        let cutoffs = try kinds.reduce(into: [CleanupKind: Int]()) {
            $0[$1] = try Self.cutoff(minimumAgeDays, kind: $1, now: now)
        }
        var result: [CleanupCandidate] = []
        for kind in CleanupKind.allCases {
            guard let cutoff = cutoffs[kind] else { continue }
            try Task.checkCancellation()
            let direct = minimumAgeDays == 0
            switch kind {
            case .gitWorktree, .mergedWorktree:
                for tree in try worktrees(kind, minimumAgeDays: minimumAgeDays).worktrees(cutoff: cutoff) {
                    result.append(CleanupCandidate(kind: kind, title: tree.url.path, bytes: tree.bytes,
                                                   source: .worktree(tree), key: tree.key))
                }
            case .aiTemporaryFiles:
                for batch in try aiFiles.scan() {
                    result.append(CleanupCandidate(kind: kind, title: batch.title, bytes: batch.bytes,
                                                   source: .ai(batch), key: batch.key))
                }
            case .rustBuildCache:
                for batch in try DevelopmentCleanup(projectFolder).rustBatches(cutoff: cutoff) {
                    result.append(CleanupCandidate(kind: kind, title: batch.title, bytes: batch.bytes,
                                                   source: .rust(batch), key: batch.key))
                }
            case .projectBuildCache:
                for file in try DevelopmentCleanup(projectFolder).buildCache(cutoff: cutoff) {
                    result.append(Self.candidate(kind, file: file))
                }
            case .packageCache:
                for url in try Self.children(brew, optional: true) where Self.bottleName(url.lastPathComponent) {
                    try Task.checkCancellation()
                    if let file = FileRecord(url), file.old(before: cutoff, checkAccess: true),
                       let candidate = try Self.cacheCandidate(kind, file: file, direct: direct) {
                        result.append(candidate)
                    }
                }
            case .compilerCache:
                for folder in try Self.children(modules, optional: true)
                    where Self.matches(folder.lastPathComponent, #"^[A-Z0-9]{5,32}$"#) && Self.safeDirectory(folder) {
                    for url in try Self.children(folder, optional: true) where Self.moduleName(url.lastPathComponent) {
                        try Task.checkCancellation()
                        if let file = FileRecord(url), file.old(before: cutoff, checkAccess: true),
                           let candidate = try Self.cacheCandidate(kind, file: file, direct: direct) {
                            result.append(candidate)
                        }
                    }
                }
            case .databaseBackup:
                guard let folder = backupFolder else { throw CleanupError("DBダンプを保管するフォルダを選択してください。") }
                result += try Self.duplicates(in: folder, cutoff: cutoff)
            case .dockerImage:
                let local = try socket()
                result += try imageStore(local).scan(cutoff: cutoff).map { image in
                    CleanupCandidate(kind: kind, title: image.tagReference, bytes: image.size,
                                     source: .image(local, image),
                                     key: "\(local.device)|\(local.inode)|\(image.id)|\(image.tagReference)|\(image.digest)")
                }
            case .dockerBuildCache:
                let socket = try socket()
                result += try dockerRecords(socket: socket, cutoff: cutoff).map { row in
                    CleanupCandidate(kind: kind, title: "Docker ビルドキャッシュ " + String(row.ID.prefix(12)),
                                     bytes: row.Size, source: .docker(socket, row.ID),
                                     key: "\(socket.device)|\(socket.inode)|\(row.ID)")
                }
            }
        }
        let redundant = CleanupCandidate.redundantBuildCacheIDs(in: result)
        return result.filter { !redundant.contains($0.id) }.sorted { ($0.title, $0.id) < ($1.title, $1.id) }
    }

    public func clean(_ candidate: CleanupCandidate, minimumAgeDays: Int, backupFolder: URL?) async throws -> String {
        try await clean(candidate, minimumAgeDays: minimumAgeDays, backupFolder: backupFolder, onProgress: nil)
    }

    public func clean(_ candidate: CleanupCandidate, minimumAgeDays: Int, backupFolder: URL?,
                      onProgress: CleanupProgressHandler?) async throws -> String {
        let cutoff = try Self.cutoff(minimumAgeDays, kind: candidate.kind, now: Int(Date().timeIntervalSince1970))
        try Task.checkCancellation()
        switch candidate.source {
        case .none:
            throw CleanupError.changed
        case .rust(let batch):
            return try await DevelopmentCleanup(projectFolder).removeRustBatch(batch, cutoff: cutoff, onProgress: onProgress)
        case .worktree(let tree):
            return try worktrees(candidate.kind, minimumAgeDays: minimumAgeDays).remove(tree, cutoff: cutoff)
        case .ai(let batch):
            return try aiFiles.remove(batch)
        case let .image(local, image):
            return try await imageStore(local).remove(image, cutoff: cutoff)
        case let .docker(previous, id):
            let current = try socket()
            guard current == previous, try dockerRecords(socket: current, cutoff: cutoff).contains(where: { $0.ID == id })
            else { throw CleanupError.changed }
            // Moby treats the id selector as a regular expression. Anchor the opaque ID.
            var filters = ["id": ["^" + id + "$"], "type": ["regular"], "private": []]
            // With no retention period, any record that is not in use may go; the scan already checked InUse.
            if minimumAgeDays > 0 { filters["until"] = ["\(minimumAgeDays * 24)h"] }
            let json = try JSONEncoder().encode(filters)
            var endpoint = URLComponents(string: "http://localhost/v1.44/build/prune")!
            endpoint.queryItems = [URLQueryItem(name: "all", value: "false"),
                                   URLQueryItem(name: "filters", value: String(decoding: json, as: UTF8.self))]
            guard let url = endpoint.url, try socket() == current else { throw CleanupError.changed }
            try Task.checkCancellation()
            let report = try JSONDecoder().decode(PruneReport.self, from: request(current.path, "POST", url))
            guard report.CachesDeleted == [id] else {
                throw CleanupError("Dockerが対象の削除を確認できませんでした。再スキャンしてください。")
            }
            return "ビルドキャッシュを削除（Docker報告 " +
                ByteCountFormatter.string(fromByteCount: report.SpaceReclaimed, countStyle: .file) + "）"
        case let .file(file, keeper, direct):
            // A candidate previewed as a Trash move cannot authorize a direct deletion.
            guard direct == (minimumAgeDays == 0) else { throw CleanupError.changed }
            let parent = file.url.deletingLastPathComponent()
            let valid: Bool
            switch candidate.kind {
            case .packageCache:
                valid = parent.physicalPath == brew.physicalPath && Self.bottleName(file.url.lastPathComponent)
            case .compilerCache:
                valid = parent.deletingLastPathComponent().physicalPath == modules.physicalPath
                    && Self.matches(parent.lastPathComponent, #"^[A-Z0-9]{5,32}$"#) && Self.moduleName(file.url.lastPathComponent)
            case .projectBuildCache:
                valid = try DevelopmentCleanup(projectFolder).isIgnoredBuildArtifact(file.url)
            case .databaseBackup:
                valid = parent.physicalPath == backupFolder?.physicalPath
                    && parent.physicalPath == keeper?.url.deletingLastPathComponent().physicalPath
            case .rustBuildCache, .dockerBuildCache, .dockerImage, .gitWorktree, .mergedWorktree, .aiTemporaryFiles:
                valid = false
            }
            guard valid, Self.safeDirectory(parent), let fresh = FileRecord(file.url),
                  fresh.stamp == file.stamp, fresh.old(before: cutoff, checkAccess: keeper == nil),
                  fresh.isIdle else { throw CleanupError.changed }
            let target = try fresh.openLocked(exclusive: true)
            defer { try? target.close() }
            if direct {
                guard keeper == nil,
                      try Self.hasRegenerableHeader(candidate.kind, handle: target) else {
                    throw CleanupError.changed
                }
                try unlinkCache(fresh)
                return "再生成できるキャッシュを削除しました"
            }
            if candidate.kind == .projectBuildCache {
                guard try DevelopmentCleanup.hasArtifactHeader(target, url: file.url) else { throw CleanupError.changed }
            }
            if let keeper {
                guard let copy = FileRecord(keeper.url), copy.stamp == keeper.stamp, copy.isIdle else {
                    throw CleanupError.changed
                }
                let retained = try copy.openLocked(exclusive: false)
                defer { try? retained.close() }
                guard try Self.sameData(target, retained), FileRecord(copy.url)?.stamp == copy.stamp else {
                    throw CleanupError.changed
                }
                try moveToTrash(fresh)
            } else {
                try moveToTrash(fresh)
            }
            return "ゴミ箱に移動しました"
        }
    }

    private func moveToTrash(_ file: FileRecord) throws {
        try Task.checkCancellation()
        guard FileRecord(file.url)?.stamp == file.stamp else { throw CleanupError.changed }
        try trash(file.url)
    }

    private static func cutoff(_ days: Int, kind: CleanupKind, now: Int) throws -> Int {
        if kind == .rustBuildCache {
            guard (0...365).contains(days) else { throw CleanupError("Rustの保管日数は0〜365日の範囲で指定してください。") }
        } else {
            let minimum = kind == .databaseBackup || kind == .projectBuildCache ? 1 : 0
            guard (minimum...3650).contains(days) else {
                throw CleanupError("保管日数は\(minimum)〜3650日の範囲で指定してください。")
            }
        }
        if days == 0 {
            switch kind {
            case .gitWorktree, .mergedWorktree:
                return now - 3 * 3_600
            default:
                break
            }
        }
        return now - days * 86_400
    }

    private func unlinkCache(_ file: FileRecord) throws {
        try Task.checkCancellation()
        let parent = file.url.deletingLastPathComponent()
        let fd = Darwin.open(parent.physicalPath, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw CleanupError.changed }
        defer { close(fd) }
        var info = stat()
        let name = file.url.lastPathComponent
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_uid == getuid(), info.st_nlink == 1,
              Stamp(info) == file.stamp, unlinkat(fd, name, 0) == 0 else { throw CleanupError.changed }
    }

    private static func hasRegenerableHeader(_ kind: CleanupKind, handle: FileHandle) throws -> Bool {
        switch kind {
        case .packageCache:
            // gzip magic, deflate method, and no reserved flags.
            guard let bytes = try handle.read(upToCount: 10), bytes.count == 10 else { return false }
            return bytes.starts(with: [0x1f, 0x8b, 0x08]) && bytes[3] & 0xe0 == 0
        case .compilerCache:
            return try handle.read(upToCount: 4) == Data("CPCH".utf8)
        default:
            return false
        }
    }

    private static func matches(_ string: String, _ pattern: String) -> Bool {
        string.range(of: pattern, options: .regularExpression) != nil
            && !string.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private static func bottleName(_ name: String) -> Bool {
        matches(name, #"^[0-9a-f]{64}--[A-Za-z0-9@+_.-]+\.bottle(?:\.[0-9]+)?\.tar\.gz$"#)
    }

    private static func moduleName(_ name: String) -> Bool {
        matches(name, #"^[A-Za-z0-9_+.]+-[A-Z0-9]{5,32}\.pcm$"#)
    }

    static func safeDirectory(_ url: URL) -> Bool {
        guard url.hasLinkFreePath,
              !url.pathComponents.contains(where: { [".Trash", ".Trashes", ".."].contains($0) }),
              let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .volumeIsLocalKey, .isUbiquitousItemKey]),
              values.isDirectory == true, values.volumeIsLocal == true, values.isUbiquitousItem != true
        else { return false }
        return true
    }

    private static func children(_ url: URL, optional: Bool) throws -> [URL] {
        var info = stat()
        if lstat(url.path, &info) != 0, errno == ENOENT, optional { return [] }
        guard safeDirectory(url) else { throw CleanupError("ローカルの実フォルダを開けませんでした。場所とアクセス権を確認してください。") }
        return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    }

    private static func cacheCandidate(_ kind: CleanupKind, file: FileRecord, direct: Bool) throws -> CleanupCandidate? {
        if direct {
            guard let handle = try? file.openLocked(exclusive: false) else { return nil }
            defer { try? handle.close() }
            guard try hasRegenerableHeader(kind, handle: handle) else { return nil }
        }
        return candidate(kind, file: file, direct: direct)
    }

    private static func candidate(_ kind: CleanupKind, file: FileRecord, keeper: FileRecord? = nil,
                                  direct: Bool = false) -> CleanupCandidate {
        let name = kind == .packageCache ? String(file.url.lastPathComponent.dropFirst(66)) : file.url.lastPathComponent
        let key = file.url.path + "|" + file.stamp.key + (direct ? "|direct" : "")
        return CleanupCandidate(kind: kind, title: name, bytes: direct ? file.allocatedBytes : file.stamp.size,
                                source: .file(file, keeper: keeper, direct: direct), key: key)
    }

    private static func duplicates(in folder: URL, cutoff: Int) throws -> [CleanupCandidate] {
        let files = try children(folder, optional: false).compactMap { url -> FileRecord? in
            guard ["sql", "dump", "backup"].contains(url.pathExtension.lowercased()) else { return nil }
            return FileRecord(url)
        }
        var candidates: [CleanupCandidate] = []
        for group in Dictionary(grouping: files, by: { $0.stamp.size }).values where group.count > 1 {
            guard group.contains(where: { $0.old(before: cutoff, checkAccess: false) }) else { continue }
            // Retain the newest verified copy, with a stable tie breaker.
            let sorted = group.sorted { ($0.stamp.modified, $0.stamp.modifiedNS, $0.url.path) >
                                       ($1.stamp.modified, $1.stamp.modifiedNS, $1.url.path) }
            var keepers: [Data: FileRecord] = [:]
            for file in sorted {
                try Task.checkCancellation()
                guard let digest = try digestOfDump(file) else { continue }
                if let keeper = keepers[digest] {
                    if file.old(before: cutoff, checkAccess: false) {
                        candidates.append(candidate(.databaseBackup, file: file, keeper: keeper))
                    }
                } else {
                    keepers[digest] = file
                }
            }
        }
        return candidates
    }

    private static func digestOfDump(_ file: FileRecord) throws -> Data? {
        guard let handle = try? file.openLocked(exclusive: false) else { return nil }
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 1024), !header.isEmpty else { return nil }
        if file.url.pathExtension.lowercased() == "sql" {
            let text = String(decoding: header, as: UTF8.self)
            guard ["--\n-- PostgreSQL database dump", "-- MySQL dump ", "-- MariaDB dump ",
                   "PRAGMA foreign_keys=OFF;\nBEGIN TRANSACTION;"].contains(where: { text.hasPrefix($0) })
            else { return nil }
        } else if !header.starts(with: Data("PGDMP".utf8)) { return nil }
        var hash = SHA256()
        hash.update(data: header)
        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        guard FileRecord(file.url)?.stamp == file.stamp else { return nil }
        return Data(hash.finalize())
    }

    private static func sameData(_ a: FileHandle, _ b: FileHandle) throws -> Bool {
        while true {
            try Task.checkCancellation()
            let first = try a.read(upToCount: 256 * 1024) ?? Data()
            let second = try b.read(upToCount: 256 * 1024) ?? Data()
            guard first == second else { return false }
            if first.isEmpty { return true }
        }
    }

    private struct DockerRecord: Decodable {
        let ID: String, recordType: String, CreatedAt: String
        private enum CodingKeys: String, CodingKey {
            case ID, recordType = "Type", CreatedAt, LastUsedAt, InUse, Shared, Size
        }
        let LastUsedAt: String?
        let InUse: Bool, Shared: Bool
        let Size: Int64
    }
    private struct DockerUsage: Decodable { let BuildCache: [DockerRecord]? }
    private struct PruneReport: Decodable { let CachesDeleted: [String]?; let SpaceReclaimed: Int64 }

    private func socket() throws -> Socket {
        let actual = socketURL.resolvingSymlinksInPath()
        var info = stat()
        guard lstat(actual.path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else {
            throw CleanupError("Docker Desktopのローカルソケットを開けません。Docker Desktopの起動を確認してください。")
        }
        return Socket(path: actual.path, inode: info.st_ino, device: info.st_dev)
    }

    private func imageStore(_ local: Socket) -> DockerImages {
        DockerImages { method, url in
            guard try socket() == local else { throw CleanupError.changed }
            return try request(local.path, method, url)
        }
    }

    private func dockerRecords(socket: Socket, cutoff: Int) throws -> [DockerRecord] {
        let url = URL(string: "http://localhost/v1.44/system/df?type=build-cache")!
        let bytes = try request(socket.path, "GET", url)
        let rows = try JSONDecoder().decode(DockerUsage.self, from: bytes).BuildCache ?? []
        let standard = ISO8601DateFormatter()
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return rows.filter { row in
            guard !row.InUse, !row.Shared, row.recordType == "regular", row.Size > 0,
                  Self.matches(row.ID, #"^[a-z0-9]{12,64}$"#) else { return false }
            let time = row.LastUsedAt ?? row.CreatedAt
            guard let date = precise.date(from: time) ?? standard.date(from: time) else { return false }
            return date.timeIntervalSince1970 <= Double(cutoff)
        }
    }

    // All Engine requests go through the selected local Unix socket.
    private static func curl(socket: String, method: String, url: URL) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.environment = ["LC_ALL": "C"]
        process.arguments = ["-q", "--silent", "--fail", "--globoff", "--noproxy", "*", "--proto", "=http",
                             "--max-time", "20", "--max-filesize", "8388608", "--unix-socket", socket,
                             "--request", method, url.absoluteString]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        var data = Data()
        do {
            while let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
                try Task.checkCancellation()
                guard data.count + chunk.count <= 8 * 1024 * 1024 else { throw CleanupError("Dockerの応答が大きすぎます。") }
                data.append(chunk)
            }
        } catch {
            if process.isRunning { process.terminate() }
            try? output.fileHandleForReading.close()
            process.waitUntilExit()
            throw error
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CleanupError("Docker Engine API v1.44への要求に失敗しました（curl \(process.terminationStatus)）。再スキャンしてください。")
        }
        return data
    }
}
