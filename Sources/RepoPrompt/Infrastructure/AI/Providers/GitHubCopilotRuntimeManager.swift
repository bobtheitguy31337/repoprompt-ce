import CryptoKit
import Darwin
import Foundation
import RepoPromptProcess
import RepoPromptShared

package struct GitHubCopilotRuntimeRelease {
    let version: String
    let architecture: String
    let url: URL
    let byteCount: Int64
    let sha256: String

    package init(version: String, architecture: String, url: URL, byteCount: Int64, sha256: String) {
        self.version = version
        self.architecture = architecture
        self.url = url
        self.byteCount = byteCount
        self.sha256 = sha256
    }

    /// https://github.com/github/copilot-cli/releases/expanded_assets/v1.0.125
    package static let current: Self = {
        let version = "1.0.125"
        #if arch(arm64)
            let architecture = "arm64"
            let byteCount: Int64 = 165_133_266
            let sha256 = "9a516ad3f782ee68bc9e18d6b85e87ac4253c53cbf2e87154a9da750563b3c1b"
        #elseif arch(x86_64)
            let architecture = "x64"
            let byteCount: Int64 = 173_402_695
            let sha256 = "6680db6edddf0af302ba8358ff0cd810db1fae9e07c301ca889ebb2c7733343a"
        #endif
        return Self(
            version: version,
            architecture: architecture,
            url: URL(string: "https://github.com/github/copilot-cli/releases/download/v\(version)/copilot-darwin-\(architecture).tar.gz")!,
            byteCount: byteCount,
            sha256: sha256
        )
    }()

    package var directoryName: String {
        "\(version)-\(architecture)"
    }
}

/// Installs the publisher's standalone CLI under RepoPrompt's application support directory.
/// CLI sign-in and session data use a separate profile owned by GitHubCopilotCLI.
package actor GitHubCopilotRuntimeManager {
    package typealias Download = @Sendable (URL, URL, Int64) async throws -> Void

    private static let executableName = "copilot"
    private static let receiptName = ".archive-sha256"
    private static let defaultRoot = URL.applicationSupportDirectory
        .appendingPathComponent(MCPFilesystemIdentity.current.applicationStateDirectoryName, isDirectory: true)
        .appendingPathComponent("Runtimes/github-copilot", isDirectory: true)

    private let root: URL
    private let release: GitHubCopilotRuntimeRelease
    private let download: Download
    private var installation: Task<URL, Error>?

    package init(
        root: URL? = nil,
        release: GitHubCopilotRuntimeRelease = .current,
        download: Download? = nil
    ) {
        self.root = root ?? Self.defaultRoot
        self.release = release
        self.download = download ?? { try await Self.download($0, to: $1, maximumBytes: $2) }
    }

    static func installedExecutableURL() -> URL? {
        installedExecutableURL(in: defaultRoot, release: .current)
    }

    package func install() async throws -> URL {
        try Task.checkCancellation()
        if let executable = Self.installedExecutableURL(in: root, release: release) { return executable }
        if let installation {
            return try await Self.waitForInstallation(installation)
        }

        let task = Task.detached(priority: .utility) { [root, release, download] in
            try await Self.install(in: root, release: release, download: download)
        }
        installation = task
        defer { installation = nil }
        return try await Self.waitForInstallation(task)
    }

    private static func waitForInstallation(_ task: Task<URL, Error>) async throws -> URL {
        try await withTaskCancellationHandler {
            let result = await task.result
            try Task.checkCancellation()
            return try result.get()
        } onCancel: {
            task.cancel()
        }
    }

    private static func install(in root: URL, release: GitHubCopilotRuntimeRelease, download: Download) async throws -> URL {
        try Task.checkCancellation()
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stage = root.appendingPathComponent(".install-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: stage) }

        let archive = stage.appendingPathComponent("copilot.tar.gz")
        try await download(release.url, archive, release.byteCount)
        try Task.checkCancellation()
        try verifyArchive(archive, release: release)

        let payload = stage.appendingPathComponent("payload", isDirectory: true)
        try files.createDirectory(at: payload, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try await extractExecutable(from: archive, into: payload)
        let executable = payload.appendingPathComponent(executableName)
        guard isRegularFile(executable) else { throw InstallError.invalidArchive }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try release.sha256.write(to: payload.appendingPathComponent(receiptName), atomically: true, encoding: .utf8)
        return try await publish(payload, in: root, release: release)
    }

    private static func publish(_ payload: URL, in root: URL, release: GitHubCopilotRuntimeRelease) async throws -> URL {
        let lockURL = root.appendingPathComponent(".publication.lock")
        let lock = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw InstallError.publicationFailed }
        defer { close(lock) }
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw InstallError.publicationFailed }
            try await Task.sleep(for: .milliseconds(20))
        }

        try Task.checkCancellation()
        if let installed = installedExecutableURL(in: root, release: release) { return installed }
        let directory = root.appendingPathComponent(release.directoryName, isDirectory: true)
        let executable = directory.appendingPathComponent(executableName)
        if renamex_np(payload.path, directory.path, UInt32(RENAME_EXCL)) == 0 { return executable }

        // Repair an incomplete version directory while holding the publication lock.
        // The rejected directory moves into the staging area for ordinary cleanup.
        var existing = stat()
        guard errno == EEXIST, lstat(directory.path, &existing) == 0,
              existing.st_mode & S_IFMT == S_IFDIR, existing.st_uid == geteuid()
        else { throw InstallError.publicationFailed }
        try Task.checkCancellation()
        guard renamex_np(payload.path, directory.path, UInt32(RENAME_SWAP)) == 0 else {
            throw InstallError.publicationFailed
        }
        return executable
    }

    private static func installedExecutableURL(in root: URL, release: GitHubCopilotRuntimeRelease) -> URL? {
        let directory = root.appendingPathComponent(release.directoryName, isDirectory: true)
        let receipt = directory.appendingPathComponent(receiptName)
        let executable = directory.appendingPathComponent(executableName)
        var entry = stat()
        guard lstat(directory.path, &entry) == 0, entry.st_mode & S_IFMT == S_IFDIR,
              lstat(receipt.path, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG,
              entry.st_size == release.sha256.utf8.count,
              (try? String(contentsOf: receipt, encoding: .utf8)) == release.sha256,
              isRegularFile(executable), FileManager.default.isExecutableFile(atPath: executable.path)
        else { return nil }
        return executable
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var entry = stat()
        return lstat(url.path, &entry) == 0 && entry.st_mode & S_IFMT == S_IFREG && entry.st_nlink == 1 && entry.st_size > 0
    }

    private static func verifyArchive(_ archive: URL, release: GitHubCopilotRuntimeRelease) throws {
        var entry = stat()
        guard lstat(archive.path, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG, entry.st_size == release.byteCount else {
            throw InstallError.checksumMismatch
        }
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        var digest = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            digest.update(data: chunk)
        }
        let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == release.sha256 else { throw InstallError.checksumMismatch }
    }

    private static func extractExecutable(from archive: URL, into directory: URL) async throws {
        let process = try ProcessLauncher.spawn(
            command: "/usr/bin/tar",
            arguments: [
                "-xzf", archive.path, "--safe-writes", "--no-same-owner", "--no-same-permissions",
                "--no-xattrs", "--no-acls", "--no-fflags", "--no-mac-metadata", "--", executableName
            ],
            environment: ["PATH": "/usr/bin:/bin", "LC_ALL": "C"],
            workingDirectory: directory.path,
            purpose: .tool,
            mergeStandardError: true
        )
        process.stdin?.closeFile()
        process.stdout.readabilityHandler = { handle in
            if handle.availableData.isEmpty { handle.readabilityHandler = nil }
        }
        defer {
            process.stdout.readabilityHandler = nil
            process.stdout.closeFile()
            process.stderr.closeFile()
        }
        let result = try await ProcessTermination.waitForTermination(
            pid: process.pid, processGroupID: process.processGroupID, timeout: 120
        )
        guard !result.timedOut, result.exitCode == 0 else { throw InstallError.invalidArchive }
    }

    private static func download(_ url: URL, to archive: URL, maximumBytes: Int64) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 900
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https" else {
            throw InstallError.downloadFailed
        }
        guard response.expectedContentLength <= maximumBytes else { throw InstallError.checksumMismatch }
        guard FileManager.default.createFile(atPath: archive.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw InstallError.downloadFailed
        }

        let file = try FileHandle(forWritingTo: archive)
        defer { try? file.close() }
        let chunkSize = 64 * 1024
        var buffer = Data()
        buffer.reserveCapacity(chunkSize)
        var remaining = maximumBytes
        for try await byte in bytes {
            buffer.append(byte)
            guard buffer.count == chunkSize else { continue }
            remaining -= Int64(buffer.count)
            guard remaining >= 0 else { throw InstallError.checksumMismatch }
            try file.write(contentsOf: buffer)
            buffer.removeAll(keepingCapacity: true)
        }
        guard Int64(buffer.count) <= remaining else { throw InstallError.checksumMismatch }
        try file.write(contentsOf: buffer)
    }

    package enum InstallError: LocalizedError {
        case downloadFailed
        case checksumMismatch
        case invalidArchive
        case publicationFailed

        package var errorDescription: String? {
            switch self {
            case .downloadFailed: "GitHub Copilot CLI could not be downloaded from GitHub."
            case .checksumMismatch: "The downloaded GitHub Copilot CLI failed SHA-256 verification."
            case .invalidArchive: "The verified GitHub Copilot CLI archive could not be unpacked."
            case .publicationFailed: "The managed GitHub Copilot CLI could not be placed in RepoPrompt’s runtime directory."
            }
        }
    }
}
