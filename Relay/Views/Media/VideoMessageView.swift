// Copyright 2026 Link Dupont
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import AVFoundation
import AVKit
import MatrixKit
import QuickLook
import SwiftUI

/// Renders a video attachment with a thumbnail preview, play and duration cues,
/// click selection, and double-click QuickLook preview.
struct VideoMessageView: View {
    @Environment(RelayClient.self) private var client
    @Environment(\.mediaAutoReveal) private var autoReveal
    @Environment(\.errorReporter) private var errorReporter
    let item: MediaItem

    /// Upload progress (0 to 1) when this video is still being sent, or nil
    /// once uploaded. Drawn as a thin bar over the bottom of the placeholder.
    var uploadProgress: Double? = nil

    /// Side length for a square gallery tile; nil renders at the media's own size.
    var tileSize: CGFloat? = nil

    /// Selection state supplied by a gallery, or nil to manage it locally.
    var isSelected: Bool? = nil
    var onSelect: (() -> Void)? = nil

    /// Overrides the default QuickLook action for gallery items.
    var onQuickLook: (() -> Void)? = nil

    init(
        item: MediaItem,
        uploadProgress: Double? = nil,
        tileSize: CGFloat? = nil,
        isSelected: Bool? = nil,
        onSelect: (() -> Void)? = nil,
        onQuickLook: (() -> Void)? = nil
    ) {
        self.item = item
        self.uploadProgress = uploadProgress
        self.tileSize = tileSize
        self.isSelected = isSelected
        self.onSelect = onSelect
        self.onQuickLook = onQuickLook
    }

    @State private var thumbnail: NSImage?
    @State private var isLoading = true
    @State private var isLocallySelected = false
    @State private var player: AVPlayer?
    @State private var isLoadingPlayback = false
    @State private var quickLookURL: URL?
    @State private var isLoadingMedia = false
    @State private var cachedVideoFileURL: URL?
    /// Why the video couldn't be loaded, set when QuickLook fell back to
    /// presenting the thumbnail.
    @State private var fullSizeError: String?

    private var download: MediaFileHelper.Download? { item.download }

    private var mediaInfo: MediaInfo? { item.info }

    private var displaySize: CGSize {
        if let tileSize { return CGSize(width: tileSize, height: tileSize) }
        return mediaInfo?.displaySize(defaultHeight: 180) ?? CGSize(width: 280, height: 180)
    }

    /// Duration in seconds (`MediaInfo` carries milliseconds).
    private var durationSeconds: TimeInterval? {
        guard let ms = mediaInfo?.duration, ms > 0 else { return nil }
        return TimeInterval(ms) / 1000
    }

    /// Whether the user revealed this media while previews were hidden.
    private var isRevealed: Bool {
        download.map { RevealedMediaStore.shared.isRevealed($0.mxcURL) } ?? false
    }

    private var shouldShow: Bool { autoReveal || isRevealed }

    private var interactionGesture: some Gesture {
        TapGesture(count: 2)
            .onEnded { handleDoubleClick() }
            .exclusively(before: TapGesture().onEnded { handleSingleClick() })
    }

    private func handleSingleClick() {
        guard shouldShow else {
            if let download { RevealedMediaStore.shared.reveal(download.mxcURL) }
            return
        }
        guard player == nil, !isLoadingPlayback else { return }
        if let onSelect {
            onSelect()
        } else if tileSize == nil {
            isLocallySelected.toggle()
        } else if let onQuickLook {
            onQuickLook()
        } else {
            Task { await openQuickLook() }
        }
    }

    private func handleDoubleClick() {
        guard shouldShow else {
            if let download { RevealedMediaStore.shared.reveal(download.mxcURL) }
            return
        }
        guard player == nil, !isLoadingPlayback else { return }
        if let onQuickLook {
            onQuickLook()
        } else {
            Task { await openQuickLook() }
        }
    }

    var body: some View {
        ZStack {
            if shouldShow {
                if let player {
                    VideoPlayer(player: player)
                        .frame(width: displaySize.width, height: displaySize.height)
                        .clipped()
                } else if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: displaySize.width, height: displaySize.height)
                        .clipped()
                        .gesture(interactionGesture)
                } else {
                    Rectangle()
                        .fill(Color(.systemGray).opacity(0.15))
                        .frame(width: displaySize.width, height: displaySize.height)
                        .overlay {
                            if isLoading {
                                ProgressView()
                            }
                        }
                        .gesture(interactionGesture)
                }
            } else {
                Rectangle()
                    .fill(Color(.systemGray).opacity(0.15))
                    .frame(width: displaySize.width, height: displaySize.height)
                    .overlay {
                        VStack(spacing: 6) {
                            Image(systemName: "eye.slash")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            Text("Media Hidden")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .gesture(interactionGesture)
            }
        }
        .overlay {
            if shouldShow, isSelected ?? (tileSize == nil && isLocallySelected) {
                Rectangle()
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.3))
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if shouldShow, player == nil, !isLoadingPlayback, thumbnail != nil {
                Button(action: startPlayback) {
                    Image(systemName: "play.fill")
                        .font(.title3)
                        .foregroundStyle(.primary)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if shouldShow, player == nil, let durationSeconds {
                Text(durationSeconds.formattedDuration)
                    .font(.caption2)
                    .fontWeight(.medium)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .padding(8)
            }
        }
        .overlay(alignment: .topLeading) {
            if shouldShow, let fullSizeError {
                Label("Video unavailable", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial)
                    .clipShape(.capsule)
                    .padding(8)
                    .help(fullSizeError)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if shouldShow, tileSize == nil, let caption = item.caption {
                Text(caption)
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial)
                    .clipShape(.rect(cornerRadius: 8))
                    .padding(8)
            }
        }
        .overlay(alignment: .bottom) {
            if let uploadProgress {
                ProgressView(value: uploadProgress)
                    .progressViewStyle(.linear)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 4)
                    .accessibilityLabel("Uploading attachment")
            }
        }
        .overlay {
            if isLoadingMedia || isLoadingPlayback {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay { ProgressView() }
            }
        }
        .quickLookPreview($quickLookURL)
        .task(id: shouldShow ? download?.mxcURL : nil) {
            guard shouldShow, let download else { return }
            isLoading = true

            // Try server-side thumbnail first.
            if let data = await client.mediaThumbnail(
                download,
                width: UInt64(displaySize.width * 2),
                height: UInt64(displaySize.height * 2)
            ) {
                thumbnail = NSImage(data: data)
            }

            // Fall back to extracting a frame from the video locally.
            if thumbnail == nil, let data = await client.mediaBytes(download) {
                let tempURL = MediaFileHelper.temporaryFileURL(for: download)
                if (try? data.write(to: tempURL)) != nil {
                    cachedVideoFileURL = tempURL
                    let asset = AVURLAsset(url: tempURL)
                    let generator = AVAssetImageGenerator(asset: asset)
                    generator.appliesPreferredTrackTransform = true
                    generator.maximumSize = CGSize(
                        width: displaySize.width * 2,
                        height: displaySize.height * 2
                    )
                    if let cgImage = try? await generator.image(at: .zero).image {
                        thumbnail = NSImage(cgImage: cgImage, size: .zero)
                    }
                }
            }

            isLoading = false
        }
    }

    private func startPlayback() {
        guard !isLoadingPlayback, player == nil, let download else { return }
        isLoadingPlayback = true

        Task {
            defer { isLoadingPlayback = false }

            do {
                let url: URL
                if let cachedVideoFileURL,
                   FileManager.default.fileExists(atPath: cachedVideoFileURL.path)
                {
                    url = cachedVideoFileURL
                } else {
                    url = try await MediaFileHelper.downloadToTemporaryFile(
                        download: download, client: client
                    )
                    cachedVideoFileURL = url
                }

                let newPlayer = AVPlayer(url: url)
                player = newPlayer
                newPlayer.play()
            } catch {
                errorReporter.report(.mediaPreviewFailed(
                    filename: download.filename,
                    reason: error.localizedDescription
                ))
            }
        }
    }

    private func openQuickLook() async {
        guard !isLoadingMedia, let download else { return }
        isLoadingMedia = true
        defer { isLoadingMedia = false }

        // Resign first responder so QLPreviewPanel can find the
        // SwiftUI .quickLookPreview handler in the responder chain.
        NSApp.keyWindow?.makeFirstResponder(nil)

        if let cached = cachedVideoFileURL, FileManager.default.fileExists(atPath: cached.path) {
            quickLookURL = cached
            return
        }

        do {
            let url = try await MediaFileHelper.downloadToTemporaryFile(
                download: download, client: client
            )
            cachedVideoFileURL = url
            quickLookURL = url
            fullSizeError = nil
        } catch {
            // Present the thumbnail we already have rather than an alert.
            if let thumbnail, let url = try? MediaFileHelper.writeThumbnailToTemporaryFile(thumbnail, for: download) {
                quickLookURL = url
                fullSizeError = error.localizedDescription
            } else {
                errorReporter.report(.mediaPreviewFailed(
                    filename: download.filename,
                    reason: error.localizedDescription
                ))
            }
        }
    }
}
