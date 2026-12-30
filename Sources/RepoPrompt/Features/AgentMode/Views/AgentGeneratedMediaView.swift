import AppKit
import AVKit
import QuickLook
import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI
import UniformTypeIdentifiers

struct AgentGeneratedMediaView: View {
    let media: AgentGeneratedMediaReference

    @State private var preview: Preview = .loading
    @State private var fullSizeURL: URL?
    @State private var loadToken: AgentAttachmentImageLoadToken?

    private let thumbnailSize = CGSize(width: 340, height: 220)

    private enum Preview {
        case loading
        case image(URL, NSImage)
        case playback(AVPlayer)
        case unavailable
    }

    var body: some View {
        Group {
            switch preview {
            case .loading:
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading media")
            case let .image(fileURL, thumbnail):
                imageThumbnail(fileURL, thumbnail: thumbnail)
            case let .playback(player):
                AgentInlineMediaPlayer(player: player)
                    .frame(maxWidth: 480)
                    .frame(height: media.kind == .audio ? 54 : 270)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            case .unavailable:
                Label("Media unavailable", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: media) {
            await loadPreview()
        }
        .onDisappear {
            loadToken?.cancel()
            loadToken = nil
        }
    }

    private func imageThumbnail(_ fileURL: URL, thumbnail: NSImage) -> some View {
        Button {
            if let localFileURL = Self.regularFileURL(fileURL) {
                fullSizeURL = localFileURL
            } else {
                preview = .unavailable
            }
        } label: {
            Image(nsImage: thumbnail)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: thumbnailSize.width, maxHeight: thumbnailSize.height)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open full-size image")
        .quickLookPreview($fullSizeURL)
    }

    private func loadPreview() async {
        loadToken?.cancel()
        loadToken = nil
        preview = .loading
        let source = media.fileURL
        let localFileURL = await Task.detached(priority: .userInitiated) {
            Self.regularFileURL(source)
        }.value
        guard !Task.isCancelled else { return }
        guard let localFileURL else {
            preview = .unavailable
            return
        }
        if media.kind == .image {
            loadThumbnail(at: localFileURL)
            return
        }

        let asset = AVURLAsset(url: localFileURL)
        let isPlayable = await (try? asset.load(.isPlayable)) == true
        guard !Task.isCancelled else { return }
        preview = isPlayable ? .playback(AVPlayer(playerItem: AVPlayerItem(asset: asset))) : .unavailable
    }

    private func loadThumbnail(at fileURL: URL) {
        let key = AgentAttachmentImageKey.thumbnail(
            path: fileURL.standardizedFileURL.path,
            pointSize: thumbnailSize,
            backingScale: NSScreen.main?.backingScaleFactor ?? 2
        )
        loadToken = AttachmentTilePreviewCache.shared.retainedImages.loadImage(for: key) { result in
            switch result {
            case let .image(decoded):
                preview = .image(fileURL, decoded.image)
            case .missing, .undecodable:
                preview = .unavailable
            }
        }
    }

    nonisolated static func regularFileURL(_ url: URL) -> URL? {
        guard url.isFileURL,
              (url.host ?? "").isEmpty,
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true
        else { return nil }
        return url
    }
}

private struct AgentInlineMediaPlayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context _: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context _: Context) {
        if view.player !== player {
            view.player?.pause()
            view.player = player
        }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator _: ()) {
        view.player?.pause()
        view.player = nil
    }
}

/// Adds a player only after a click on an exact workspace audio or video link.
@MainActor
struct AgentAssistantMediaLinks<Content: View>: View {
    let files: WorkspaceFilesViewModel
    let workspaceID: UUID?
    @ViewBuilder let content: () -> Content
    @Environment(\.markdownFileLinkOpener) private var fallbackOpener
    @State private var linkedMedia: AgentGeneratedMediaReference?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            content()
                .environment(\.markdownFileLinkOpener, opener)
            if let linkedMedia {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(linkedMedia.fileURL.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button {
                            self.linkedMedia = nil
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close media preview")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    AgentGeneratedMediaView(media: linkedMedia)
                }
                .frame(maxWidth: 480, alignment: .leading)
            }
        }
    }

    private var opener: MarkdownFileLinkOpener {
        MarkdownFileLinkOpener { target in
            if let workspaceID, let media = await resolve(target, workspaceID: workspaceID) {
                if linkedMedia?.fileURL != media.fileURL {
                    linkedMedia = media
                }
                return true
            }
            return await fallbackOpener?.open(target) ?? false
        }
    }

    private func resolve(
        _ target: MarkdownFileLinkTarget,
        workspaceID: UUID
    ) async -> AgentGeneratedMediaReference? {
        let path = target.normalizedPath
        guard files.currentWorkspaceID == workspaceID,
              let type = UTType(filenameExtension: (path as NSString).pathExtension),
              let input = try? WorkspaceExactFileInput.parse(path)
        else { return nil }

        let kind: AgentGeneratedMediaReference.Kind
        if type.conforms(to: .audio) {
            kind = .audio
        } else if type.conforms(to: .movie) || type.conforms(to: .video) {
            kind = .video
        } else {
            return nil
        }

        let roots = files.visibleRootFolders.map {
            WorkspaceRootRef(id: $0.id, name: $0.name, fullPath: $0.fullPath)
        }
        let namespace = WorkspaceLookupContext.visibleWorkspace.exactFileNamespace(storeRoots: roots)
        guard let resolution = try? await files.workspaceFileContextStore.resolveExactExistingWorkspaceFile(
            input,
            namespace: namespace
        ), case let .matched(match) = resolution,
        files.currentWorkspaceID == workspaceID,
        let root = files.visibleRootFolders.first(where: { $0.id == match.file.rootID }),
        let fileURL = AgentGeneratedMediaView.regularFileURL(URL(fileURLWithPath: match.file.fullPath))
        else { return nil }

        let rootURL = URL(fileURLWithPath: root.fullPath, isDirectory: true).resolvingSymlinksInPath()
        let canonicalFileURL = fileURL.resolvingSymlinksInPath()
        guard StandardizedPath.isDescendant(canonicalFileURL.path, of: rootURL.path) else { return nil }
        return AgentGeneratedMediaReference(id: UUID(), kind: kind, fileURL: canonicalFileURL)
    }
}
