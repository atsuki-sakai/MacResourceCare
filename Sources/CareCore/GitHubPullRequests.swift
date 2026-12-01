import Foundation

/// Uses the signed-in GitHub CLI to find pull requests for a pushed branch.
enum GitHubPullRequests {
    static let defaultBackupRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MacResourceCare/worktree-backups", isDirectory: true)

    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("-") && name.range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil
    }

    /// owner/name for a github.com remote over HTTPS or SSH. Other hosts have no pull requests to look up.
    static func repository(fromRemoteURL url: String) -> String? {
        let patterns = [
            #"^https://(?:[^@/]+@)?github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?/?$"#,
            #"^(?:ssh://)?git@github\.com[:/]([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?/?$"#
        ]
        for pattern in patterns {
            guard let expression = try? NSRegularExpression(pattern: pattern),
                  let match = expression.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)),
                  let owner = Range(match.range(at: 1), in: url), let name = Range(match.range(at: 2), in: url)
            else { continue }
            let repository = "\(url[owner])/\(url[name])"
            return isPlainName(String(url[owner])) && isPlainName(String(url[name])) ? repository : nil
        }
        return nil
    }

    static let lookup: PullRequestLookup = { repository, branch in
        guard let gh = executable() else {
            throw CleanupError("PRを確認するGitHub CLI（gh）が見つかりません。/opt/homebrew/bin などにインストールしてください。")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let result = try CommandOutput.run(gh.path, ["pr", "list", "--repo", repository, "--head", branch,
                                                     "--state", "all", "--json", "number", "--limit", "1"],
            environment: ["HOME": home, "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "LC_ALL": "C",
                          "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "NO_COLOR": "1"],
            timeoutSeconds: 30)
        guard result.code == 0, let rows = try? JSONSerialization.jsonObject(with: result.data) as? [Any] else {
            throw CleanupError("GitHub CLI（gh）でPRを確認できませんでした。gh auth status でログインを確認してください。")
        }
        return !rows.isEmpty
    }

    private static func executable() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
            .map { URL(fileURLWithPath: $0).appendingPathComponent("gh") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}
