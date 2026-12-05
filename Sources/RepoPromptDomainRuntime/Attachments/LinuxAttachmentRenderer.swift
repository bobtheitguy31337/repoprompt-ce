#if os(Linux)
    import Foundation
    import RepoPromptLinuxAttachments

    enum LinuxAttachmentRenderer {
        enum Input {
            case bytes(Data)
            case file(URL)
        }

        enum Result {
            case image(ImageMediaType, Data)
            case tooLarge
            case invalid
        }

        static func render(
            _ input: Input,
            pdf: Bool = false,
            sourceDimension: Int,
            sourcePixels: Int,
            outputDimension: Int,
            flattenAlpha: Bool,
            quality: Int32
        ) -> Result {
            var output: UnsafeMutableRawPointer?
            var outputSize = 0

            func render(_ path: UnsafePointer<CChar>?, _ bytes: UnsafeRawBufferPointer?) -> rp_attachment_result {
                rp_render_attachment(
                    path, bytes?.baseAddress, bytes?.count ?? 0, pdf ? 1 : 0,
                    Int32(clamping: sourceDimension), sourcePixels, Int32(clamping: outputDimension),
                    flattenAlpha ? 1 : 0, quality, &output, &outputSize
                )
            }

            let result = switch input {
            case let .bytes(bytes): bytes.withUnsafeBytes { render(nil, $0) }
            case let .file(url): url.path.withCString { render($0, nil) }
            }
            defer { rp_free_attachment(output) }
            if result == RP_ATTACHMENT_TOO_LARGE { return .tooLarge }
            guard let output, outputSize > 0 else { return .invalid }
            let format: ImageMediaType = result == RP_ATTACHMENT_PNG ? .png : .jpeg
            return .image(format, Data(bytes: output, count: outputSize))
        }
    }
#endif
