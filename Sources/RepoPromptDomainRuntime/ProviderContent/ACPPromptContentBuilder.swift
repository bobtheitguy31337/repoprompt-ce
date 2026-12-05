import Foundation
import RepoPromptWorkspaceCore
#if canImport(UniformTypeIdentifiers)
    import UniformTypeIdentifiers
#endif

package enum ACPPromptContentBuilder {
    package enum Error: LocalizedError, Equatable {
        case unreadableLocalAttachment(String)

        package var errorDescription: String? {
            switch self {
            case let .unreadableLocalAttachment(path):
                "Unable to read attachment at \(path)."
            }
        }
    }

    package static func blocks(
        text: String,
        attachments: [AgentFileAttachment],
        oracleAttachments: [OracleAttachment] = []
    ) throws -> [[String: Any]] {
        let imageAttachments = attachments.filter { $0.kind == .image }
        let planned = try AttachmentEncoding.plan(oracleAttachments, route: .acp)
        let body = AttachmentEncoding.prependingInlineText(of: planned, to: text)
        var blocks: [[String: Any]] = []
        if !body.isEmpty || (imageAttachments.isEmpty && planned.isEmpty) {
            blocks.append([
                "type": "text",
                "text": body
            ])
        }

        for attachment in imageAttachments {
            if let block = try imageBlock(for: attachment) {
                blocks.append(block)
            }
        }
        for item in planned {
            switch item.delivery {
            case let .nativeImage(mediaType, data):
                if let annotation = item.titleAnnotation {
                    blocks.append([
                        "type": "text",
                        "text": annotation
                    ])
                }
                blocks.append([
                    "type": "image",
                    "mimeType": mediaType.rawValue,
                    "data": data.base64EncodedString()
                ])
            case .inlineText:
                break
            case .nativeDocument:
                throw item.undeclaredRung(on: .acp)
            }
        }

        return blocks
    }

    private static func imageBlock(for attachment: AgentFileAttachment) throws -> [String: Any]? {
        switch attachment.source {
        case let .localFile(rawPath):
            let url: URL
            let data: Data
            do {
                url = try localImageFileURL(exactPath: rawPath)
                data = try Data(contentsOf: url)
            } catch {
                throw Error.unreadableLocalAttachment(rawPath)
            }
            return [
                "type": "image",
                "mimeType": mimeType(forPathExtension: url.pathExtension, fallbackTitle: attachment.title),
                "data": data.base64EncodedString(),
                "uri": url.absoluteString
            ]
        case let .url(rawURL):
            let urlString = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !urlString.isEmpty else { return nil }
            let extensionCandidate = URL(string: urlString)?.pathExtension
            return [
                "type": "image",
                "mimeType": mimeType(forPathExtension: extensionCandidate, fallbackTitle: attachment.title),
                "uri": urlString
            ]
        }
    }

    /// The Codable attachment format also permits legacy CWD-relative native paths.
    /// This platform bridge validates native text without trimming, URL decoding,
    /// home expansion or lexical dot/symlink resolution.
    private static func localImageFileURL(exactPath: String) throws -> URL {
        let platformPath: String = if exactPath.hasPrefix("/") {
            try WorkspaceAbsolutePath.nativeText(exactPath).utf8ForPlatform()
        } else {
            try WorkspaceRelativePath.nativeText(exactPath).utf8ForPlatform()
        }
        return URL(fileURLWithPath: platformPath)
    }

    private static func mimeType(forPathExtension pathExtension: String?, fallbackTitle: String?) -> String {
        let candidates = [pathExtension, fallbackTitle.flatMap { URL(fileURLWithPath: $0).pathExtension }]
        for candidate in candidates {
            let ext = candidate?.trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines)) ?? ""
            guard !ext.isEmpty else { continue }
            #if canImport(UniformTypeIdentifiers)
                if let mimeType = UTType(filenameExtension: ext)?.preferredMIMEType,
                   mimeType.lowercased().hasPrefix("image/")
                {
                    return mimeType
                }
            #else
                let mimeType: String? = switch ext.lowercased() {
                case "jpg", "jpeg": "image/jpeg"
                case "png": "image/png"
                case "gif": "image/gif"
                case "webp": "image/webp"
                case "heic", "heif": "image/heic"
                case "tif", "tiff": "image/tiff"
                case "bmp": "image/bmp"
                case "avif": "image/avif"
                default: nil
                }
                if let mimeType { return mimeType }
            #endif
        }
        return "image/png"
    }
}
