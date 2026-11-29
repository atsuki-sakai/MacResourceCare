import CryptoKit
import Foundation
import XCTest
@testable import CareCore

final class DockerImagesTests: XCTestCase {
    private let id = "sha256:" + String(repeating: "a", count: 64)
    private let digest = "sha256:" + String(repeating: "b", count: 64)

    private final class Daemon {
        let id: String, digest: String
        var containers = [[String: String]]()
        var tags = ["postgres:16"]
        var tagged = "2021-01-02T03:04:05.987654321Z"
        var deletes = [URL]()
        init(_ id: String, _ digest: String) { self.id = id; self.digest = digest }
        func request(_ method: String, _ url: URL) throws -> Data {
            let value: Any
            switch (method, url.path) {
            case ("GET", "/v1.44/images/json"):
                value = [["Created": 100, "Id": id, "RepoTags": tags, "RepoDigests": ["postgres@\(digest)"]]]
            case ("GET", "/v1.44/containers/json"):
                XCTAssertEqual(url.query, "all=1")
                value = containers
            case ("GET", "/v1.44/images/\(id)/json"):
                value = ["Id": id, "Created": "2020-01-01T00:00:00Z", "RepoTags": tags, "RepoDigests": ["postgres@\(digest)"],
                         "Architecture": "arm64", "Os": "linux", "Size": 400, "Metadata": ["LastTagTime": tagged]] as [String: Any]
            case ("DELETE", "/v1.44/images/\(id)"):
                XCTAssertEqual(url.query, "force=false&noprune=true")
                deletes.append(url)
                value = [["Deleted": id]]
            default: throw CocoaError(.featureUnsupported)
            }
            return try JSONSerialization.data(withJSONObject: value)
        }
    }

    func testOnlyOfficialSingleTagSingleDigestAndLocalOldImagesQualify() throws {
        let d = Daemon(id, digest), cutoff = 1_800_000_000
        let store = DockerImages(request: d.request)
        XCTAssertEqual(try store.scan(cutoff: cutoff).map(\.tagReference), ["postgres:16"])
        d.tagged = "0001-01-01T00:00:00Z"
        XCTAssertTrue(try store.scan(cutoff: cutoff).isEmpty)
        d.tagged = "2029-01-01T00:00:00Z"
        XCTAssertTrue(try store.scan(cutoff: cutoff).isEmpty)
        d.tagged = "2021-01-01T00:00:00Z"
        d.containers = [["ImageID": id, "State": "exited"]]
        XCTAssertTrue(try store.scan(cutoff: cutoff).isEmpty)
        d.containers = []
        for tags in [["postgres:16", "postgres:latest"], ["company/postgres:16"], ["registry.example/postgres:16"], ["postgres:$(bad)"]] {
            d.tags = tags
            XCTAssertTrue(try store.scan(cutoff: cutoff).isEmpty)
        }
        XCTAssertNil(DockerImages.names(tags: ["postgres:16"], digests: ["redis@\(digest)"]))
        XCTAssertNil(DockerImages.names(tags: ["postgres:16"], digests: []))
    }

    func testUnavailableRegistryAndStateChangeDuringVerificationPreventDelete() async throws {
        let d = Daemon(id, digest), cutoff = 1_800_000_000
        let store = DockerImages(request: d.request)
        let copy = try XCTUnwrap(store.scan(cutoff: cutoff).first)
        do {
            _ = try await store.remove(copy, cutoff: cutoff) { _ in throw URLError(.notConnectedToInternet) }
            XCTFail("Registry verification is mandatory")
        } catch { XCTAssertTrue(d.deletes.isEmpty) }
        do {
            _ = try await store.remove(copy, cutoff: cutoff) { _ in
                d.containers = [["ImageID": self.id, "State": "created"]]
                return self.digest
            }
            XCTFail("Container started using the image")
        } catch { XCTAssertTrue(d.deletes.isEmpty) }
        d.containers = []
        let result = try await store.remove(copy, cutoff: cutoff) { _ in self.digest }
        XCTAssertEqual(d.deletes.count, 1)
        XCTAssertTrue(result.contains("docker pull --platform linux/arm64 docker.io/library/postgres@\(digest) && docker tag \(id) postgres:16"))
    }

    func testDigestAndPlatformSpecificImageConfigAreVerifiedUsingAnonymousToken() async throws {
        func digestOf(_ data: Data) -> String {
            "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let manifest = try JSONSerialization.data(withJSONObject: ["schemaVersion": 2, "config": ["digest": id]])
        let child = digestOf(manifest)
        let index = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 2, "manifests": [["digest": child, "platform": ["os": "linux", "architecture": "arm64", "variant": "v8"]]]
        ])
        let root = digestOf(index)
        let image = DockerImageCopy(id: id, repository: "postgres", tag: "16", digest: root, architecture: "arm64",
                                    variant: nil, size: 500, lastTagged: Date())
        var calls = 0
        var tamper = false
        let fetch: (URLRequest) async throws -> Data = { req in
            calls += 1
            let url = try XCTUnwrap(req.url)
            switch url.host {
            case "auth.docker.io":
                XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
                XCTAssertFalse(url.absoluteString.contains(":16"))
                return Data(#"{"token":"test-fixture"}"#.utf8)
            case "registry-1.docker.io":
                XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer test-fixture")
                XCTAssertTrue(url.path.hasPrefix("/v2/library/postgres/manifests/sha256:"))
                if url.lastPathComponent == root { return index }
                return tamper ? Data("changed".utf8) : manifest
            default: throw URLError(.unsupportedURL)
            }
        }
        let recovered = try await OfficialRegistry.verify(image, fetch: fetch)
        XCTAssertEqual(recovered, root)
        XCTAssertEqual(calls, 3)
        tamper = true
        do { _ = try await OfficialRegistry.verify(image, fetch: fetch); XCTFail("Digest mismatch") } catch {}
    }
}
