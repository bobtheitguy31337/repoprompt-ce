import CryptoKit
import Foundation
import RepoPromptApp
import XCTest

final class GitHubCopilotRuntimeManagerTests: XCTestCase {
    func testInstallsOnlyTheVerifiedExecutableAndCoalescesRequests() async throws {
        let root = try makeRoot()
        let archive = Self.archive
        let release = Self.release(for: archive)
        let fixture = GitHubCopilotDownloadFixture(archive: archive)
        let manager = GitHubCopilotRuntimeManager(root: root, release: release, download: fixture.download)

        async let first = manager.install()
        async let second = manager.install()
        let (firstURL, secondURL) = try await (first, second)
        XCTAssertEqual(firstURL, secondURL)
        XCTAssertEqual(try String(contentsOf: firstURL, encoding: .utf8), "fixture executable\n")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: firstURL.path))
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: root.path)), [release.directoryName, ".publication.lock"])
        XCTAssertEqual(
            try Set(FileManager.default.contentsOfDirectory(atPath: firstURL.deletingLastPathComponent().path)),
            ["copilot", ".archive-sha256"]
        )
        let installedAgain = try await manager.install()
        XCTAssertEqual(installedAgain, firstURL)
        let downloadCount = await fixture.count
        XCTAssertEqual(downloadCount, 1)
    }

    func testChecksumMismatchLeavesNoInstallAndCanBeRetried() async throws {
        let root = try makeRoot()
        let archive = Self.archive
        let release = Self.release(for: archive)
        let fixture = GitHubCopilotDownloadFixture(archive: archive, damagesFirstDownload: true)
        let manager = GitHubCopilotRuntimeManager(root: root, release: release, download: fixture.download)

        do {
            _ = try await manager.install()
            XCTFail("Expected rejection of an archive with a different digest")
        } catch GitHubCopilotRuntimeManager.InstallError.checksumMismatch {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)

        let installed = try await manager.install()
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: installed.path))
        let downloadCount = await fixture.count
        XCTAssertEqual(downloadCount, 2)
    }

    func testReplacesAnIncompleteVersionDirectory() async throws {
        let root = try makeRoot()
        let archive = Self.archive
        let release = Self.release(for: archive)
        let existing = root.appendingPathComponent(release.directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        let oldPayload = existing.appendingPathComponent("partial")
        try Data([0]).write(to: oldPayload)
        let fixture = GitHubCopilotDownloadFixture(archive: archive)
        let manager = GitHubCopilotRuntimeManager(root: root, release: release, download: fixture.download)

        let installed = try await manager.install()
        XCTAssertEqual(try String(contentsOf: installed, encoding: .utf8), "fixture executable\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldPayload.path))
    }

    func testCancellationPropagatesToTheDownloadAndRemovesStaging() async throws {
        let root = try makeRoot()
        let downloadStarted = expectation(description: "download started")
        let manager = GitHubCopilotRuntimeManager(root: root, release: Self.release(for: Self.archive)) { _, _, _ in
            downloadStarted.fulfill()
            try await Task.sleep(for: .seconds(5))
            throw GitHubCopilotRuntimeManager.InstallError.downloadFailed
        }
        let installation = Task { try await manager.install() }
        await fulfillment(of: [downloadStarted], timeout: 5)
        installation.cancel()
        do {
            _ = try await installation.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    private func makeRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rp-copilot-install-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private static let archive = Data(base64Encoded: "H4sIAAAAAAAC/+3TQQrCMBBA0aw9RY+QGmrOU+OogZJInECPb+imoGsr0v82M8xmVj/kR5yymm+yjR+GZTbv09qjW/fl7p3zprNmA/WpY2kvzT5d46y1SCezhKrjeZKDwX7EW8pFLr/tvz999N/T/yay3qV0ISeVpKQPAAAAAAAAAAAAAADwd15v4Sd4ACgAAA==")!

    private static func release(for archive: Data) -> GitHubCopilotRuntimeRelease {
        GitHubCopilotRuntimeRelease(
            version: "fixture",
            architecture: "test",
            url: URL(string: "https://example.test/copilot.tar.gz")!,
            byteCount: Int64(archive.count),
            sha256: SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        )
    }
}

private actor GitHubCopilotDownloadFixture {
    let archive: Data
    let damagesFirstDownload: Bool
    private(set) var count = 0

    init(archive: Data, damagesFirstDownload: Bool = false) {
        self.archive = archive
        self.damagesFirstDownload = damagesFirstDownload
    }

    func download(url _: URL, to destination: URL, expectedSize: Int64) async throws {
        count += 1
        var bytes = archive
        if damagesFirstDownload, count == 1 { bytes[bytes.startIndex] ^= 0x01 }
        XCTAssertEqual(Int64(bytes.count), expectedSize)
        await Task.yield()
        try bytes.write(to: destination)
    }
}
