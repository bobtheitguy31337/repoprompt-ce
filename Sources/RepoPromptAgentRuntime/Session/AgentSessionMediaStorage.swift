import Darwin
import Foundation
import ImageIO
import RepoPromptDomainRuntime

package enum AgentSessionMediaStorage {
    package enum Error: LocalizedError {
        case invalidImage
        case imageUnavailable

        package var errorDescription: String? {
            switch self {
            case .invalidImage: "Codex returned an invalid or oversized image."
            case .imageUnavailable: "Codex did not return a readable image."
            }
        }
    }

    private static let maximumImageBytes = 32 * 1024 * 1024
    private static let maximumEncodedBytes = 4 * ((maximumImageBytes + 2) / 3)

    private static let imageExtensions = [
        "public.png": "png", "com.compuserve.gif": "gif",
        "public.jpeg": "jpg", "org.webmproject.webp": "webp"
    ]

    private static func generatedFolder(in sessionFolder: URL) -> URL {
        sessionFolder.appendingPathComponent("generated", isDirectory: true)
    }

    /// Resolve from the current session store, never from a path supplied by a transcript.
    package static func locateGeneratedImage(
        _ media: AgentGeneratedMediaReference, sessionID: UUID, store: AgentSessionAttachmentStore
    ) -> URL? {
        let ext = media.fileURL.pathExtension
        guard media.kind == .image, imageExtensions.values.contains(ext) else { return nil }
        let session = store.sessionFolderURL(sessionID: sessionID)
        let folder = generatedFolder(in: session)
        let candidate = folder.appendingPathComponent(media.id.uuidString).appendingPathExtension(ext)
        for directory in [store.rootURL, session, folder] {
            guard let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink == false
            else { return nil }
        }
        guard let values = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false
        else { return nil }
        return candidate
    }

    static func storeCodexImage(
        id: UUID,
        savedPath: String?,
        inlineResult: String?,
        codexHome: URL,
        store: AgentSessionAttachmentStore,
        sessionID: UUID
    ) throws -> AgentGeneratedMediaReference {
        let savedImage = savedPath.flatMap { readCodexImage(path: $0, codexHome: codexHome) }
        let inlineImage = { () -> Data? in
            guard let inlineResult, !inlineResult.isEmpty, inlineResult.utf8.count <= maximumEncodedBytes else { return nil }
            return Data(base64Encoded: inlineResult)
        }
        guard let data = savedImage ?? inlineImage() else {
            throw Error.imageUnavailable
        }
        guard data.count <= maximumImageBytes,
              let image = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(image),
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64_000_000 / height,
              let fileExtension = imageExtensions[type as String]
        else { throw Error.invalidImage }

        let sessionFolder = store.sessionFolderURL(sessionID: sessionID)
        // Share the existing session deletion and orphan cleanup without putting generated
        // originals in the composer attachment eviction pool.
        let folder = generatedFolder(in: sessionFolder)
        for directory in [store.rootURL, sessionFolder, folder] {
            let values = try? directory.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values?.isSymbolicLink != true else { throw Error.imageUnavailable }
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fileURL = folder.appendingPathComponent(id.uuidString).appendingPathExtension(fileExtension)
        try data.write(to: fileURL, options: .atomic)
        return AgentGeneratedMediaReference(id: id, kind: .image, fileURL: fileURL)
    }

    private static func readCodexImage(path: String, codexHome: URL) -> Data? {
        guard path.hasPrefix("/") else { return nil }
        let expectedRoot = codexHome.resolvingSymlinksInPath()
            .appendingPathComponent("generated_images", isDirectory: true)
        let source = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard source.path.hasPrefix(expectedRoot.path + "/") else { return nil }

        let descriptor = open(source.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0,
              info.st_size <= maximumImageBytes
        else { return nil }
        return try? handle.read(upToCount: maximumImageBytes + 1)
    }
}
