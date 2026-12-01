import Darwin
import Foundation

struct DevelopmentWorktree: Sendable {
    let url: URL
    let repository: URL
    let head: String
    let branch: String?
    let bytes: Int64
    let key: String
    /// Ignored paths, relative to the worktree, that cannot be regenerated and are copied out before removal.
    let preserved: [String]
}

/// Answers whether GitHub has a pull request, in any state, whose head is `branch` in `repository` (owner/name).
typealias PullRequestLookup = @Sendable (_ repository: String, _ branch: String) throws -> Bool

/// Each action starts from a user-selected primary checkout, never a global list of directories.
struct DevelopmentCleanup {
    let root: URL
    private let otherMergedBranches: Bool
    private let requireMergedDetached: Bool
    private let pullRequests: PullRequestLookup
    private let backupRoot: URL

    init(_ folder: URL?, otherMergedBranches: Bool = false, requireMergedDetached: Bool = false,
         pullRequests: @escaping PullRequestLookup = GitHubPullRequests.lookup,
         backupRoot: URL = GitHubPullRequests.defaultBackupRoot) throws {
        self.otherMergedBranches = otherMergedBranches
        self.requireMergedDetached = requireMergedDetached
        self.pullRequests = pullRequests
        self.backupRoot = backupRoot
        guard let folder, CleanupEngine.safeDirectory(folder) else {
            throw CleanupError("ローカルの主Gitリポジトリのフォルダを選択してください。")
        }
        root = URL(fileURLWithPath: folder.physicalPath, isDirectory: true)
        guard CleanupEngine.safeDirectory(root.appendingPathComponent(".git")),
              try gitPath(root, ["rev-parse", "--show-toplevel"]) == root.path else {
            throw CleanupError("Gitの主作業ディレクトリを指定してください。")
        }
    }

    func git(_ directory: URL, _ arguments: [String], input: Data? = nil,
                     allowInterruption: Bool = true) throws -> CommandOutput {
        try CommandOutput.run("/usr/bin/git", ["--no-optional-locks", "-c", "core.hooksPath=/dev/null",
            "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false", "-c", "core.ignoreStat=false",
            "-c", "core.fileMode=true", "-C", directory.path] + arguments, input: input, allowInterruption: allowInterruption)
    }

    func gitPath(_ directory: URL, _ arguments: [String]) throws -> String? {
        let result = try git(directory, arguments)
        guard result.code == 0, var path = String(data: result.data, encoding: .utf8), path.last == "\n" else { return nil }
        path.removeLast()
        return URL(fileURLWithPath: path).physicalPath
    }

    private enum Checkout: Equatable {
        case detached
        case branch(String)

        var branchName: String? {
            if case .branch(let name) = self { return name }
            return nil
        }
    }

    private struct Entry {
        let url: URL
        let head: String
        let checkout: Checkout?

        init(url: URL, head: String, fields: [String]) {
            self.url = url
            self.head = head
            // Locked, prunable and unknown records carry extra fields and cannot be candidates.
            if fields.count == 3, fields[2] == "detached" {
                checkout = .detached
            } else if fields.count == 3, fields[2].hasPrefix("branch refs/heads/") {
                checkout = .branch(String(fields[2].dropFirst("branch refs/heads/".count)))
            } else {
                checkout = nil
            }
        }
    }

    private func entries() throws -> [Entry] {
        let result = try git(root, ["worktree", "list", "--porcelain", "-z"])
        guard result.code == 0 else { throw CleanupError("Gitワークツリー一覧を取得できませんでした。") }
        var entries: [Entry] = [], fields: [String] = []
        for field in result.data.split(separator: 0, omittingEmptySubsequences: false) {
            if !field.isEmpty {
                guard let text = String(data: Data(field), encoding: .utf8) else { throw CleanupError.changed }
                fields.append(text)
                continue
            }
            if let path = fields.first, path.hasPrefix("worktree ") {
                let url = URL(fileURLWithPath: String(path.dropFirst(9)), isDirectory: true)
                let head = fields.first(where: { $0.hasPrefix("HEAD ") }).map { String($0.dropFirst(5)) } ?? ""
                entries.append(Entry(url: url, head: head, fields: fields))
            }
            fields.removeAll(keepingCapacity: true)
        }
        guard entries.first?.url.physicalPath == root.path else { throw CleanupError.changed }
        return entries
    }

    func cargoCheckouts() throws -> [URL] {
        let common = root.appendingPathComponent(".git").path
        return try entries().compactMap { entry in
            let tree = URL(fileURLWithPath: entry.url.physicalPath, isDirectory: true)
            guard entry.checkout != nil, CleanupEngine.safeDirectory(tree),
                  try gitPath(tree, ["rev-parse", "--show-toplevel"]) == tree.path,
                  try gitPath(tree, ["rev-parse", "--path-format=absolute", "--git-common-dir"]) == common
            else { return nil }
            if tree.path != root.path {
                guard let path = try gitPath(tree, ["rev-parse", "--absolute-git-dir"]),
                      URL(fileURLWithPath: path).deletingLastPathComponent().path == common + "/worktrees",
                      CleanupEngine.safeDirectory(URL(fileURLWithPath: path)) else { return nil }
            }
            return tree
        }
    }

    func worktrees(cutoff: Int) throws -> [DevelopmentWorktree] {
        let entries = try entries()
        var output: [DevelopmentWorktree] = []
        for entry in entries.dropFirst() {
            try Task.checkCancellation()
            if let tree = try inspect(entry, entries: entries, cutoff: cutoff) { output.append(tree) }
        }
        return output
    }

    func remove(_ previous: DevelopmentWorktree, cutoff: Int) throws -> String {
        let all = try entries()
        guard root == previous.repository, let entry = all.dropFirst().first(where: { $0.url == previous.url }),
              let current = try inspect(entry, entries: all, cutoff: cutoff), current.key == previous.key else {
            throw CleanupError.changed
        }
        let finalEntries = try entries()
        guard let latest = finalEntries.dropFirst().first(where: { $0.url == current.url }),
              latest.checkout == entry.checkout, latest.head == current.head,
              let primary = finalEntries.first,
              current.branch == nil || primary.checkout == all.first?.checkout,
              try eligibility(latest, primary: primary) != nil,
              try preservedPaths(current.url) == current.preserved else {
            throw CleanupError.changed
        }
        try Task.checkCancellation()
        let backup = try backUp(current)
        // Allow Git to finish updating both the directory and the registry once removal has begun.
        let result = try git(root, ["worktree", "remove", "--", current.url.path], allowInterruption: false)
        guard result.code == 0 else { throw CleanupError("Gitがワークツリーの削除を拒否しました。再検索してください。") }
        let retainedBranch = current.branch.map { "保持したブランチ \($0)。" } ?? ""
        let saved = backup.map { "無視していた設定ファイルの退避先 \($0.path)。" } ?? ""
        return "作業コピーを削除しました。\(retainedBranch)\(saved)復元用コミット \(current.head)"
    }

    private enum Eligibility {
        /// The HEAD is already part of the primary checkout's branch.
        case integrated
        /// The HEAD has been pushed and GitHub has a pull request for the branch.
        case pullRequest
    }

    private func eligibility(_ entry: Entry, primary: Entry) throws -> Eligibility? {
        guard Self.oid(entry.head), let checkout = entry.checkout else { return nil }
        if checkout == .detached {
            guard !otherMergedBranches else { return nil }
            if !requireMergedDetached { return .integrated }
        }
        if let branch = checkout.branchName {
            guard branch != primary.checkout?.branchName,
                  (branch.hasPrefix("codex/") || branch.hasPrefix("claude/")) != otherMergedBranches else { return nil }
        }
        // The branch in the linked checkout would retain its own tip even if it had never been integrated.
        // Require ancestry of the primary checkout's actual branch HEAD independently of branch retention.
        if primary.checkout?.branchName != nil, Self.oid(primary.head),
           try git(root, ["merge-base", "--is-ancestor", entry.head, primary.head]).code == 0 {
            return .integrated
        }
        if let branch = checkout.branchName, try hasPullRequest(branch: branch, head: entry.head) {
            return .pullRequest
        }
        return nil
    }

    private func configValue(_ key: String) throws -> String? {
        let result = try git(root, ["config", "--get", key])
        guard result.code == 0 else { return nil }
        let value = String(decoding: result.data, as: UTF8.self).trimmingCharacters(in: .newlines)
        return value.isEmpty ? nil : value
    }

    /// The HEAD must already be on a remote-tracking branch, so the commits survive on the remote.
    private func hasPullRequest(branch: String, head: String) throws -> Bool {
        let listed = try git(root, ["remote"])
        guard listed.code == 0 else { return false }
        let remotes = String(decoding: listed.data, as: UTF8.self).split(separator: "\n").map(String.init)
        let upstreamRemote = try configValue("branch.\(branch).remote")
        let upstreamBranch = try configValue("branch.\(branch).merge")
            .flatMap { $0.hasPrefix("refs/heads/") ? String($0.dropFirst("refs/heads/".count)) : nil }
        for remote in remotes where GitHubPullRequests.isPlainName(remote) {
            let remoteBranch = remote == upstreamRemote ? upstreamBranch ?? branch : branch
            let ref = "refs/remotes/\(remote)/\(remoteBranch)"
            guard try git(root, ["rev-parse", "--verify", "--quiet", ref + "^{commit}"]).code == 0,
                  try git(root, ["merge-base", "--is-ancestor", head, ref]).code == 0,
                  let url = try configValue("remote.\(remote).url"),
                  let repository = GitHubPullRequests.repository(fromRemoteURL: url) else { continue }
            if try pullRequests(repository, remoteBranch) { return true }
        }
        return false
    }

    private func inspect(_ entry: Entry, entries: [Entry], cutoff: Int) throws -> DevelopmentWorktree? {
        let tree = entry.url
        let home = FileManager.default.homeDirectoryForCurrentUser
        var codexRoots = [home.appendingPathComponent(".codex/worktrees").physicalPath]
        if let base = ProcessInfo.processInfo.environment["CODEX_HOME"], base.hasPrefix("/") {
            codexRoots.append(URL(fileURLWithPath: base).appendingPathComponent("worktrees").physicalPath)
        }
        var info = stat()
        guard !codexRoots.contains(where: { tree.physicalPath.hasPrefix($0 + "/") }),
              lstat(tree.path, &info) == 0 else { return nil }
        guard let primary = entries.first, entry.checkout != nil, Self.oid(entry.head), tree.physicalPath != root.path,
              CleanupEngine.safeDirectory(tree), !tree.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !entries.contains(where: { $0.url.physicalPath.hasPrefix(tree.physicalPath + "/") }),
              !tree.physicalPath.hasPrefix(root.appendingPathComponent(".git").path + "/"),
              let metadataPath = try gitPath(tree, ["rev-parse", "--absolute-git-dir"]),
              let common = try gitPath(tree, ["rev-parse", "--path-format=absolute", "--git-common-dir"]),
              common == root.appendingPathComponent(".git").path else { return nil }
        let metadata = URL(fileURLWithPath: metadataPath, isDirectory: true)
        guard metadata.deletingLastPathComponent().path == common + "/worktrees", CleanupEngine.safeDirectory(metadata),
              try gitPath(tree, ["rev-parse", "--show-toplevel"]) == tree.physicalPath else { return nil }

        // Preserve per-worktree refs, in-progress operations and unrecognised administrative state.
        let allowed = ["HEAD", "commondir", "gitdir", "index", "ORIG_HEAD", "COMMIT_EDITMSG", "logs", "refs"]
        guard let children = try? FileManager.default.contentsOfDirectory(atPath: metadata.path),
              Set(children).isSubset(of: allowed), children.contains("index"), children.contains("HEAD") else { return nil }
        if children.contains("refs") {
            let refs = metadata.appendingPathComponent("refs")
            guard CleanupEngine.safeDirectory(refs),
                  (try? FileManager.default.contentsOfDirectory(atPath: refs.path).isEmpty) == true else { return nil }
        }
        let logs = metadata.appendingPathComponent("logs")
        if FileManager.default.fileExists(atPath: logs.path) {
            guard CleanupEngine.safeDirectory(logs),
                  (try? FileManager.default.contentsOfDirectory(atPath: logs.path)) == ["HEAD"] else { return nil }
        }
        // Status may ask configured filters to process file content. Do not execute project-defined helpers.
        let drivers = try git(tree, ["config", "--get-regexp", #"^(filter\..*\.(process|clean)|extensions\.partialclone|remote\..*\.promisor)$"#])
        guard drivers.code == 1, let reason = try eligibility(entry, primary: primary) else { return nil }
        // A pushed branch with a pull request is finished work, however recently it was touched.
        // Its local reflog may still name rebased commits; those are not kept once the work is on the remote.
        let limit = reason == .pullRequest ? Int.max : cutoff
        guard let contents = try Self.oldTree(tree, cutoff: limit),
              try Self.oldTree(metadata, cutoff: limit) != nil,
              try reason == .pullRequest || historySurvives(entry.head, metadata: metadata) else { return nil }
        if children.contains("COMMIT_EDITMSG") {
            let file = metadata.appendingPathComponent("COMMIT_EDITMSG")
            guard try savedCommitMessage(file, matches: entry.head) else { return nil }
        }
        // The working copy can be restored only when the commit's tree and blobs are available locally.
        let objects = try git(root, ["rev-list", "--objects", "--no-object-names", "--missing=print", entry.head + "^{tree}"])
        guard objects.code == 0, !objects.data.isEmpty, objects.errors.isEmpty,
              objects.data.split(separator: 10).allSatisfy({ Self.oid(String(decoding: $0, as: UTF8.self)) }) else { return nil }
        let index = try git(tree, ["ls-files", "-v", "--stage", "-z"])
        guard index.code == 0, index.data.split(separator: 0).allSatisfy({ record in
            // H indicates an ordinary cached entry. Reject skip-worktree, assume-unchanged, gitlinks and unmerged stages.
            guard let tab = record.firstIndex(of: 9) else { return false }
            let parts = record[..<tab].split(separator: 32)
            return parts.count == 4 && parts[0].elementsEqual("H".utf8) && parts[3].elementsEqual("0".utf8)
                && ["100644", "100755", "120000"].contains(String(decoding: parts[1], as: UTF8.self))
        }) else { return nil }
        guard let preserved = try preservedPaths(tree) else { return nil }
        // +D checks open descriptors, mapped files and processes with a working directory anywhere below this root.
        let usage = try CommandOutput.run("/usr/sbin/lsof", ["-nP", "-t", "+D", tree.path])
        guard usage.code == 1, usage.data.isEmpty, usage.errors.isEmpty else { return nil }
        let metadataUsage = try CommandOutput.run("/usr/sbin/lsof", ["-nP", "-t", "+D", metadata.path])
        guard metadataUsage.code == 1, metadataUsage.data.isEmpty, metadataUsage.errors.isEmpty else { return nil }
        let branch = entry.checkout?.branchName
        let primaryBranch = branch == nil ? nil : primary.checkout?.branchName
        let key = [root.path, tree.physicalPath, contents.stamp.key, entry.head, branch ?? "", primaryBranch ?? ""]
            .joined(separator: "\0")
        return DevelopmentWorktree(url: tree, repository: root, head: entry.head, branch: branch, bytes: contents.bytes,
                                   key: key, preserved: preserved)
    }

    /// Build outputs and dependency folders that the next build or install recreates.
    private static let regenerableFolders: Set<String> = [
        "target", "node_modules", ".build", ".next", ".nuxt", ".svelte-kit", ".output", ".turbo", ".parcel-cache",
        ".cache", "dist", "build", "coverage", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache",
        ".venv", "venv", ".gradle", "DerivedData", "Pods", ".expo", ".angular", ".terraform"
    ]
    private static let backupLimit: Int64 = 100 * 1_048_576
    private static let backupEntryLimit = 2_000

    /// Ignored paths to copy out before removal, or nil when the worktree holds changes, untracked files,
    /// unusual file types, or more ignored data than can be backed up.
    private func preservedPaths(_ tree: URL) throws -> [String]? {
        let status = try git(tree, ["status", "--porcelain=v1", "-z", "--ignored=matching", "--untracked-files=all",
                                    "--ignore-submodules=none"])
        guard status.code == 0 else { return nil }
        var paths: [String] = []
        var bytes: Int64 = 0
        var entries = 0
        for record in status.data.split(separator: 0) {
            let line = String(decoding: record, as: UTF8.self)
            // Anything other than an ignored entry is uncommitted work.
            guard line.hasPrefix("!! ") else { return nil }
            var path = String(line.dropFirst(3))
            if path.hasSuffix("/") { path.removeLast() }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
                  !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            if parts.contains(where: Self.regenerableFolders.contains) || parts.last == ".DS_Store"
                || path.hasSuffix(".pyc") { continue }
            guard let size = Self.backupSize(tree.appendingPathComponent(path)) else { return nil }
            bytes += size.bytes
            entries += size.entries
            guard bytes <= Self.backupLimit, entries <= Self.backupEntryLimit else { return nil }
            paths.append(path)
        }
        return paths.sorted()
    }

    private static func backupSize(_ url: URL) -> (bytes: Int64, entries: Int)? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == getuid() else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFREG, S_IFLNK: return (info.st_size, 1)
        case S_IFDIR: break
        default: return nil
        }
        var failed = false
        guard let iterator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [],
                                                            errorHandler: { _, _ in failed = true; return false })
        else { return nil }
        var total: (bytes: Int64, entries: Int) = (0, 1)
        for case let item as URL in iterator {
            var child = stat()
            guard lstat(item.path, &child) == 0, child.st_uid == getuid() else { return nil }
            switch child.st_mode & S_IFMT {
            case S_IFREG, S_IFLNK: total.bytes += child.st_size
            case S_IFDIR: break
            default: return nil
            }
            total.entries += 1
            guard total.bytes <= backupLimit, total.entries <= backupEntryLimit else { return nil }
        }
        return failed ? nil : total
    }

    private func backUp(_ tree: DevelopmentWorktree) throws -> URL? {
        guard !tree.preserved.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let folder = backupRoot.appendingPathComponent(root.lastPathComponent, isDirectory: true)
            .appendingPathComponent(formatter.string(from: Date()) + "-" + tree.url.lastPathComponent, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let files = folder.appendingPathComponent("files", isDirectory: true)
        for path in tree.preserved {
            let destination = files.appendingPathComponent(path)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: tree.url.appendingPathComponent(path), to: destination)
        }
        let note = """
        元の作業コピー: \(tree.url.path)
        ブランチ: \(tree.branch ?? "（detached）")
        コミット: \(tree.head)
        files/ の中身を、作り直した作業コピーの同じ場所へ戻してください。

        """
        try Data(note.utf8).write(to: folder.appendingPathComponent("RESTORE.txt"))
        return folder
    }

    private func savedCommitMessage(_ file: URL, matches head: String) throws -> Bool {
        // Git leaves the submitted message after a commit. Preserve a different message, which could still be a draft.
        guard let record = FileRecord(file), record.stamp.size < 2_000_000,
              let handle = try? record.openLocked(exclusive: false) else { return false }
        defer { try? handle.close() }
        let draft = try handle.readToEnd() ?? Data()
        let commit = try git(root, ["cat-file", "commit", head])
        guard commit.code == 0, let separator = commit.data.range(of: Data([10, 10])) else { return false }
        return draft.elementsEqual(commit.data[separator.upperBound...])
    }

    private static func oid(_ value: String) -> Bool {
        [40, 64].contains(value.utf8.count) && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func historySurvives(_ head: String, metadata: URL) throws -> Bool {
        var commits: Set<String> = [head]
        for name in ["ORIG_HEAD", "logs/HEAD"] {
            let file = metadata.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            guard let record = FileRecord(file), record.stamp.size < 2_000_000,
                  let handle = try? record.openLocked(exclusive: false) else { return false }
            defer { try? handle.close() }
            let log = try handle.readToEnd() ?? Data()
            for line in log.split(separator: 10) {
                let count = name == "ORIG_HEAD" ? 1 : 2
                let fields = line.split(separator: 32, maxSplits: count, omittingEmptySubsequences: false)
                guard fields.count >= count else { return false }
                for bytes in fields.prefix(count) {
                    let hash = String(decoding: bytes, as: UTF8.self)
                    guard Self.oid(hash) else { return false }
                    if hash.contains(where: { $0 != "0" }) { commits.insert(hash) }
                }
            }
        }
        // A branch must retain every commit referenced by this worktree's own HEAD history.
        guard commits.count < 1500 else { return false }
        let dangling = try git(root, ["rev-list", "--max-count=1"] + commits.sorted() + ["--not", "--branches"])
        return dangling.code == 0 && dangling.data.isEmpty
    }

    private static func oldTree(_ tree: URL, cutoff: Int) throws -> (bytes: Int64, stamp: Stamp)? {
        var base = stat()
        guard lstat(tree.path, &base) == 0, base.st_uid == getuid(), base.st_mtimespec.tv_sec <= cutoff else { return nil }
        var failed = false
        guard let iterator = FileManager.default.enumerator(at: tree, includingPropertiesForKeys: nil,
                    options: [], errorHandler: { _, _ in failed = true; return false }) else { return nil }
        var bytes: Int64 = 0
        for case let item as URL in iterator {
            try Task.checkCancellation()
            var info = stat()
            guard lstat(item.path, &info) == 0, info.st_uid == getuid(), info.st_dev == base.st_dev,
                  info.st_mtimespec.tv_sec <= cutoff, info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
            switch info.st_mode & S_IFMT {
            case S_IFREG, S_IFLNK: bytes += info.st_size
            case S_IFDIR: break
            default: return nil
            }
        }
        return failed ? nil : (bytes, Stamp(base))
    }

    private func folders(_ parent: URL) throws -> [URL] {
        guard CleanupEngine.safeDirectory(parent) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    }

    private func isTrackedManifest(_ name: String) throws -> Bool {
        guard FileRecord(root.appendingPathComponent(name)) != nil else { return false }
        return try git(root, ["ls-files", "--error-unmatch", "--", name]).code == 0
    }

    private func relative(_ url: URL) -> String? {
        guard url.physicalPath.hasPrefix(root.path + "/"), url.hasLinkFreePath else { return nil }
        return String(url.physicalPath.dropFirst(root.path.count + 1))
    }

    private static let objectPattern = #"^\.build/[A-Za-z0-9_]+-apple-macosx[^/]*/(debug|release)/[A-Za-z0-9_.-]+\.build/[A-Za-z0-9_.+-]+\.swift\.o$"#
    private static let rustPattern = #"^target/(debug|release)/deps/lib[A-Za-z0-9_]+-[a-f0-9]{8,32}\.rmeta$"#

    func buildCache(cutoff: Int) throws -> [FileRecord] {
        var urls: [URL] = []
        if try isTrackedManifest("Package.swift") {
            for triple in try folders(root.appendingPathComponent(".build")) where triple.lastPathComponent.contains("-apple-macosx") {
                for config in ["debug", "release"] {
                    for target in try folders(triple.appendingPathComponent(config)) where target.lastPathComponent.hasSuffix(".build") {
                        urls += try folders(target).filter { $0.lastPathComponent.hasSuffix(".swift.o") }
                    }
                }
            }
        }
        if try isTrackedManifest("Cargo.toml") {
            for config in ["debug", "release"] {
                urls += try folders(root.appendingPathComponent("target/\(config)/deps")).filter { $0.pathExtension == "rmeta" }
            }
        }
        var records: [String: FileRecord] = [:]
        for url in urls {
            try Task.checkCancellation()
            guard let name = relative(url), Self.artifactPattern(name) != nil, let file = FileRecord(url),
                  file.old(before: cutoff, checkAccess: true) else { continue }
            records[name] = file
        }
        guard !records.isEmpty else { return [] }
        // check-ignore omits tracked files by default. NUL framing also keeps filenames out of git's option parser.
        let data = Data((records.keys.sorted().joined(separator: "\0") + "\0").utf8)
        let result = try git(root, ["check-ignore", "-z", "--stdin"], input: data)
        guard result.code == 0 || result.code == 1 else { throw CleanupError("Gitの除外設定を確認できませんでした。") }
        return result.data.split(separator: 0).compactMap { records[String(decoding: $0, as: UTF8.self)] }
    }

    private static func artifactPattern(_ path: String) -> String? {
        guard !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        if path.range(of: objectPattern, options: .regularExpression) != nil { return "Package.swift" }
        if path.range(of: rustPattern, options: .regularExpression) != nil { return "Cargo.toml" }
        return nil
    }

    func isIgnoredBuildArtifact(_ url: URL) throws -> Bool {
        guard let path = relative(url), let manifest = Self.artifactPattern(path), try isTrackedManifest(manifest) else { return false }
        return try git(root, ["check-ignore", "-q", "--", path]).code == 0
    }

    static func hasArtifactHeader(_ file: FileHandle, url: URL) throws -> Bool {
        let header = try file.read(upToCount: 16) ?? Data()
        guard header.count == 16 else { return false }
        if url.pathExtension == "rmeta" { return header.starts(with: [0x72, 0x75, 0x73, 0x74, 0x00]) }
        return header.starts(with: [0xcf, 0xfa, 0xed, 0xfe]) && header[12..<16].elementsEqual([1, 0, 0, 0])
    }
}

/// Shell-free, bounded subprocesses run with only the environment needed for local reads.
struct CommandOutput {
    let code: Int32
    let data: Data
    let errors: Data

    static func run(_ executable: String, _ arguments: [String], input: Data? = nil,
                    allowInterruption: Bool = true, environment: [String: String]? = nil,
                    timeoutSeconds: Int = 45) throws -> CommandOutput {
        try Task.checkCancellation()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("care-git-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let out = folder.appendingPathComponent("out"), err = folder.appendingPathComponent("err")
        let stdin = folder.appendingPathComponent("in")
        try (input ?? Data()).write(to: stdin)
        try Data().write(to: out); try Data().write(to: err)
        let read = try FileHandle(forReadingFrom: stdin), output = try FileHandle(forWritingTo: out), error = try FileHandle(forWritingTo: err)
        defer { try? read.close(); try? output.close(); try? error.close() }
        let process = Process()
        process.qualityOfService = .utility
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment ?? ["PATH": "/usr/bin:/bin:/usr/sbin", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1",
            "GIT_NO_REPLACE_OBJECTS": "1", "GIT_ALLOW_PROTOCOL": ""]
        process.standardInput = read; process.standardOutput = output; process.standardError = error
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        let deadline = DispatchTime.now() + .seconds(timeoutSeconds)
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        let maximum: UInt64 = 16 * 1024 * 1024
        while done.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            if !allowInterruption { continue }
            try Task.checkCancellation()
            guard DispatchTime.now() < deadline, try output.offset() <= maximum, try error.offset() <= maximum else {
                throw CleanupError("開発用ファイルの検査が上限を超えたため中断しました。")
            }
        }
        guard try output.offset() <= maximum, try error.offset() <= maximum else { throw CleanupError.changed }
        return try CommandOutput(code: process.terminationStatus, data: Data(contentsOf: out), errors: Data(contentsOf: err))
    }
}
