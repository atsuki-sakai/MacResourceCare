import Darwin
import Foundation

public struct RepositoryDiscoveryResult: Sendable {
    public let repositories: [URL]
    public let warnings: [String]

    public init(repositories: [URL], warnings: [String] = []) {
        self.repositories = repositories
        self.warnings = warnings
    }
}

/// Discovery only locates primary checkouts. Cleanup verifies Git registration and eligibility separately.
public actor RepositoryDiscovery {
    public static let shared = RepositoryDiscovery()

    private let roots: [URL]?
    private var cached: (at: TimeInterval, result: RepositoryDiscoveryResult)?

    public init(roots: [URL]? = nil) { self.roots = roots }

    public func scan() async throws -> RepositoryDiscoveryResult {
        try Task.checkCancellation()
        let uptime = ProcessInfo.processInfo.systemUptime
        if let cached, uptime - cached.at < 300 { return cached.result }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots = roots ?? Self.localRoots(home: home)
        let result = try Self.search(roots: roots, home: home)
        try Task.checkCancellation()
        cached = (ProcessInfo.processInfo.systemUptime, result)
        return result
    }

    private static func localRoots(home: URL) -> [URL] {
        let fm = FileManager.default
        var roots = [home, URL(fileURLWithPath: "/Users/Shared", isDirectory: true)]
        let src = URL(fileURLWithPath: "/usr/local/src", isDirectory: true)
        if fm.fileExists(atPath: src.path) { roots.append(src) }
        // Include top-level user-created locations such as /Projects as well as external development drives.
        if let entries = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: "/"), includingPropertiesForKeys: nil,
                                                      options: .skipsHiddenFiles) {
            roots += entries.filter { !systemFolders.contains($0.lastPathComponent) }
        }
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeIsReadOnlyKey]
        let volumes = fm.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? []
        roots += volumes.filter { volume in
            guard volume.deletingLastPathComponent().path == "/Volumes",
                  let flags = try? volume.resourceValues(forKeys: keys) else { return false }
            return flags.volumeIsLocal == true && flags.volumeIsReadOnly == false
        }
        return roots
    }

    private static let systemFolders: Set<String> = [
        "Applications", "System", "Library", "Users", "Volumes", "Network", "bin", "sbin", "dev", "etc",
        "private", "var", "tmp", "cores", "usr", "home", "net", "Backups.backupdb", "lost+found"
    ]
    private static let skippedFolders: Set<String> = [
        ".git", ".svn", ".hg", ".build", ".gradle", ".m2", ".cargo", ".rustup", ".cache", ".npm",
        ".pnpm-store", ".yarn", ".venv", ".tox", ".terraform", ".next", ".nuxt", ".turbo", ".wrangler",
        ".Trash", ".Trashes", ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100", ".TemporaryItems",
        ".timemachine", ".snapshots", "Backups.backupdb", ".ssh", ".gnupg", ".docker", ".colima",
        ".worktrees", ".codex", ".claude", "node_modules", "vendor", "Pods", "target", "DerivedData",
        "__pycache__", "build", "dist", "venv", "Carthage"
    ]

    private static func search(roots: [URL], home: URL) throws -> RepositoryDiscoveryResult {
        var visited = Set<String>(), repositories: [URL] = []
        var unreadable = 0
        let homeLibrary = home.appendingPathComponent("Library").physicalPath
        for original in roots {
            try Task.checkCancellation()
            let base = URL(fileURLWithPath: original.standardizedFileURL.physicalPath, isDirectory: true)
            var rootInfo = stat(), volumeInfo = statfs()
            guard original.isFileURL else { continue }
            guard lstat(base.path, &rootInfo) == 0 else {
                if errno == EACCES || errno == EPERM { unreadable += 1 }
                continue
            }
            guard rootInfo.st_mode & S_IFMT == S_IFDIR,
                  base.hasLinkFreePath, statfs(base.path, &volumeInfo) == 0,
                  volumeInfo.f_flags & UInt32(MNT_LOCAL) != 0 else { continue }
            let isVolumeRoot = base.deletingLastPathComponent().path == "/Volumes"
            var pending = [base]
            while let directory = pending.popLast() {
                try Task.checkCancellation()
                let path = directory.path
                guard path != homeLibrary, path != "/opt/homebrew", !visited.contains(path) else { continue }
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_dev == rootInfo.st_dev,
                      info.st_flags & UInt32(SF_DATALESS) == 0 else { continue }
                visited.insert(path)
                if (try? directory.resourceValues(forKeys: [.isPackageKey]).isPackage) == true { continue }
                let fd = Darwin.open(path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard fd >= 0 else {
                    if errno == EACCES || errno == EPERM { unreadable += 1 }
                    continue
                }
                guard let stream = fdopendir(fd) else { close(fd); unreadable += 1; continue }
                do {
                    defer { closedir(stream) }
                    var gitInfo = stat()
                    if fstatat(fd, ".git", &gitInfo, AT_SYMLINK_NOFOLLOW) == 0 {
                        // A .git file belongs to a linked worktree/submodule; its owning repository handles it.
                        guard gitInfo.st_mode & S_IFMT == S_IFDIR, gitInfo.st_uid == getuid() else { continue }
                        var head = stat(), objects = stat()
                        if fstatat(fd, ".git/HEAD", &head, AT_SYMLINK_NOFOLLOW) == 0,
                           head.st_mode & S_IFMT == S_IFREG,
                           fstatat(fd, ".git/objects", &objects, AT_SYMLINK_NOFOLLOW) == 0,
                           objects.st_mode & S_IFMT == S_IFDIR {
                            repositories.append(directory)
                        }
                    }
                    var children: [URL] = []
                    while true {
                        try Task.checkCancellation()
                        errno = 0
                        guard let entry = readdir(stream) else {
                            if errno != 0 { unreadable += 1 }
                            break
                        }
                        let type = entry.pointee.d_type
                        guard type == DT_DIR || type == DT_UNKNOWN else { continue }
                        let name = withUnsafePointer(to: &entry.pointee.d_name) {
                            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(validatingUTF8: $0) }
                        }
                        guard let name, name != ".", name != "..", !skippedFolders.contains(name) else { continue }
                        if isVolumeRoot && path == base.path && systemFolders.contains(name) {
                            if name == "Users" {
                                for account in [NSUserName(), "Shared"] {
                                    children.append(directory.appendingPathComponent("Users/" + account, isDirectory: true))
                                }
                            }
                            continue
                        }
                        children.append(directory.appendingPathComponent(name, isDirectory: true))
                    }
                    if path == home.physicalPath {
                        let priority: Set<String> = ["Desktop", "Documents", "Developer", "Projects", "src", "Code"]
                        children.sort { !priority.contains($0.lastPathComponent) && priority.contains($1.lastPathComponent) }
                    }
                    pending.append(contentsOf: children)
                }
            }
        }
        let warnings = unreadable == 0 ? [] : ["リポジトリ検索で読み取れないフォルダが\(unreadable)件ありました。"]
        return RepositoryDiscoveryResult(repositories: repositories.sorted { $0.path < $1.path }, warnings: warnings)
    }
}
