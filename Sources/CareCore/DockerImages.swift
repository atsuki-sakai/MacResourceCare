import CryptoKit
import Foundation

struct DockerImageCopy: Equatable, Sendable {
    let id: String
    let repository: String
    let tag: String
    let digest: String
    let architecture: String
    let variant: String?
    let size: Int64
    let lastTagged: Date

    var tagReference: String { "\(repository):\(tag)" }
    var platform: String { "linux/" + architecture + (variant.map { "/" + $0 } ?? "") }

    func restore(using manifest: String) -> String {
        let exact = "docker.io/library/\(repository)@\(manifest)"
        return "docker pull --platform \(platform) \(exact) && docker tag \(id) \(tagReference)"
    }
}

struct DockerImages {
    typealias Transport = (String, URL) throws -> Data
    let request: Transport
    private let base = "http://localhost/v1.44/"

    private struct Image: Decodable {
        let Id: String
        let RepoTags: [String]?
        let RepoDigests: [String]?
        let Created: Int64
    }
    private struct Container: Decodable { let ImageID: String }
    private struct Inspection: Decodable {
        struct TagMetadata: Decodable { let LastTagTime: String? }
        let Id: String
        let Created: String?
        let RepoTags: [String]?
        let RepoDigests: [String]?
        let Size: Int64?
        let Os: String?
        let Architecture: String?
        let Variant: String?
        let Metadata: TagMetadata?
    }
    private struct DeleteResponse: Decodable { let Deleted: String? }

    private func read<T: Decodable>(_ path: String, as type: T.Type) throws -> T {
        try Task.checkCancellation()
        return try JSONDecoder().decode(type, from: request("GET", URL(string: base + path)!))
    }

    private func referencedIDs() throws -> Set<String> {
        Set(try read("containers/json?all=1", as: [Container].self).map(\.ImageID))
    }

    func scan(cutoff: Int) throws -> [DockerImageCopy] {
        let images = try read("images/json?all=0&digests=1", as: [Image].self)
        let inUse = try referencedIDs()
        var available: [DockerImageCopy] = []
        for image in images where image.Created > 0 && image.Created <= cutoff && !inUse.contains(image.Id) {
            guard Self.isDigest(image.Id), Self.names(tags: image.RepoTags, digests: image.RepoDigests) != nil else { continue }
            if let copy = try inspect(image.Id, cutoff: cutoff) { available.append(copy) }
        }
        return available
    }

    /// Use the immutable local ID for deletion. Removing by tag could race a concurrent retag.
    func remove(_ image: DockerImageCopy, cutoff: Int,
                verify: (DockerImageCopy) async throws -> String = OfficialRegistry.verify) async throws -> String {
        guard try inspect(image.id, cutoff: cutoff) == image, try !referencedIDs().contains(image.id) else {
            throw CleanupError.changed
        }
        let manifest = try await verify(image)
        let restore = image.restore(using: manifest)
        guard try inspect(image.id, cutoff: cutoff) == image, try !referencedIDs().contains(image.id) else {
            throw CleanupError.changed
        }
        try Task.checkCancellation()
        do {
            let endpoint = URL(string: base + "images/\(image.id)?force=false&noprune=true")!
            let result = try JSONDecoder().decode([DeleteResponse].self, from: request("DELETE", endpoint))
            guard result.contains(where: { $0.Deleted == image.id }) else { throw CleanupError.changed }
        } catch {
            throw CleanupError("Dockerで削除完了を確認できませんでした。必要な場合の復元: \(restore)（\(error.localizedDescription)）")
        }
        return "Dockerイメージを削除しました。復元: \(restore)"
    }

    private func inspect(_ id: String, cutoff: Int) throws -> DockerImageCopy? {
        let obj = try read("images/\(id)/json", as: Inspection.self)
        // Created is the upstream build date. Require independent local tag-age evidence.
        guard obj.Id == id, obj.Os == "linux", let arch = obj.Architecture, ["amd64","arm64"].contains(arch),
              let names = Self.names(tags: obj.RepoTags, digests: obj.RepoDigests),
              let size = obj.Size, size > 0,
              let created = Self.timestamp(obj.Created), let tagged = Self.timestamp(obj.Metadata?.LastTagTime),
              [created,tagged].allSatisfy({ $0.timeIntervalSince1970 > 0 && $0.timeIntervalSince1970 <= Double(cutoff) }) else { return nil }
        let variant = obj.Variant.flatMap { $0.isEmpty ? nil : $0 }
        guard variant == nil || variant == "v8" && arch == "arm64" else { return nil }
        return DockerImageCopy(id: id, repository: names.repo, tag: names.tag, digest: names.digest,
                               architecture: arch, variant: variant, size: size, lastTagged: tagged)
    }

    private static func timestamp(_ string: String?) -> Date? {
        guard let string else { return nil }
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: string) { return date }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: string)
    }

    static func isDigest(_ s: String) -> Bool {
        s.range(of: #"\Asha256:[a-f0-9]{64}\z"#, options: .regularExpression) != nil
    }

    static func names(tags: [String]?, digests: [String]?) -> (repo: String, tag: String, digest: String)? {
        func unqualified(_ value: String) -> Substring {
            for prefix in ["docker.io/library/", "index.docker.io/library/", "library/"] where value.hasPrefix(prefix) {
                return value.dropFirst(prefix.count)
            }
            return value[...]
        }
        guard let tags, tags.count == 1, let digests, digests.count == 1 else { return nil }
        let tag = unqualified(tags[0]).split(separator: ":", omittingEmptySubsequences: false)
        let digest = unqualified(digests[0]).split(separator: "@", omittingEmptySubsequences: false)
        guard tag.count == 2, digest.count == 2, tag[0] == digest[0], isDigest(String(digest[1])),
              tag[0].range(of: #"\A[a-z0-9]+(?:[._-][a-z0-9]+)*\z"#, options: .regularExpression) != nil,
              tag[1].range(of: #"\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z"#, options: .regularExpression) != nil
        else { return nil }
        return (String(tag[0]), String(tag[1]), String(digest[1]))
    }
}

/// Restrict all requests, cookies and credentials to anonymous public Docker Hub endpoints.
private final class NoRegistryRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

enum OfficialRegistry {
    private struct Token: Decodable { let token: String }
    private struct Manifest: Decodable {
        struct Descriptor: Decodable {
            struct Platform: Decodable { let architecture: String; let os: String; let variant: String? }
            let digest: String
            let platform: Platform?
        }
        let schemaVersion: Int
        let config: Descriptor?
        let manifests: [Descriptor]?
    }

    static func verify(_ image: DockerImageCopy) async throws -> String {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config, delegate: NoRegistryRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await verify(image) { request in
            let (bytes, response) = try await session.bytes(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= 2_097_152 else {
                throw CleanupError("Docker Hubで復元用のマニフェストを確認できませんでした。")
            }
            var result = Data()
            for try await byte in bytes {
                guard result.count < 2_097_152 else { throw CleanupError("レジストリの応答が大きすぎます。") }
                result.append(byte)
            }
            return result
        }
    }

    /// Verify the registry payload by digest, then match its config digest to the exact local image ID.
    static func verify(_ image: DockerImageCopy, fetch: (URLRequest) async throws -> Data) async throws -> String {
        var auth = URLComponents(string: "https://auth.docker.io/token")!
        auth.queryItems = [URLQueryItem(name: "service", value: "registry.docker.io"),
                           URLQueryItem(name: "scope", value: "repository:library/\(image.repository):pull")]
        let token = try JSONDecoder().decode(Token.self, from: await fetch(URLRequest(url: auth.url!))).token
        guard !token.isEmpty, token.utf8.count <= 16_384,
              token.unicodeScalars.allSatisfy({ (33...126).contains($0.value) }) else { throw CleanupError.changed }
        func read(_ digest: String) async throws -> Manifest {
            guard DockerImages.isDigest(digest) else { throw CleanupError.changed }
            var req = URLRequest(url: URL(string: "https://registry-1.docker.io/v2/library/\(image.repository)/manifests/\(digest)")!)
            req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            req.setValue("application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json", forHTTPHeaderField: "Accept")
            let data = try await fetch(req)
            let actual = "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == actual else { throw CleanupError.changed }
            let manifest = try JSONDecoder().decode(Manifest.self, from: data)
            guard manifest.schemaVersion == 2 else { throw CleanupError.changed }
            return manifest
        }
        let root = try await read(image.digest)
        if root.config?.digest == image.id { return image.digest }
        let matches = (root.manifests ?? []).filter {
            guard let platform = $0.platform, platform.architecture == image.architecture, platform.os == "linux" else { return false }
            if platform.variant == image.variant { return true }
            return image.architecture == "arm64" && Set([platform.variant ?? "", image.variant ?? ""]) == ["", "v8"]
        }
        guard matches.count == 1, try await read(matches[0].digest).config?.digest == image.id else {
            throw CleanupError("Docker Hub上でローカルイメージと一致する内容を検証できませんでした。")
        }
        // Retain the original index reference as well as its platform-specific image contents.
        return image.digest
    }
}
