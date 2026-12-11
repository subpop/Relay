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

import AppKit
import MatrixKit
import QuickLook
import SwiftUI

/// The data and interactions needed to show a gallery outside its message row.
struct GalleryGridPresentation: Identifiable {
    let id = UUID()
    let items: [GalleryItem]
    let selectedIndex: Binding<Int?>
    let onSelect: (Int) -> Void
    let onQuickLook: (Int) -> Void
}

/// Renders a gallery message (MSC4274): images and videos as a slightly
/// fanned stack of cards that you drag to flip through, and a bubble below
/// holding audio and file items as compact rows and the shared caption.
struct GalleryMessageView: View {
    @Environment(RelayClient.self) private var client
    @Environment(\.timelineActions) private var timelineActions
    @Environment(\.swipeOffset) private var swipeOffset
    @Environment(\.errorReporter) private var errorReporter
    @AppStorage("appearance.coloredBubbles") private var coloredBubbles = false

    let message: ObservableTimelineEvent
    let caption: String
    let items: [GalleryItem]
    let isOutgoing: Bool

    /// Upload progress (0 to 1) while the gallery is still being sent.
    var uploadProgress: Double? = nil

    var showsGalleryGridButton = true

    @State private var deck = GalleryDeck()
    /// The deck as it was when the current drag began, nil when idle.
    @State private var dragStartDeck: GalleryDeck?
    /// Horizontal displacement of the top card within the current flip.
    @State private var dragOffset: CGFloat = 0
    @State private var selectedGalleryIndex: Int?
    @State private var quickLookURL: URL?
    @State private var quickLookURLs: [URL] = []
    @State private var isLoadingQuickLook = false

    private static let cardSize: CGFloat = 220
    /// Room around the cards for the fan.
    private static let fanMargin: CGFloat = 24
    /// Drag distance that flips one card.
    private static let flipDistance: CGFloat = 80

    private static var width: CGFloat { cardSize + fanMargin * 2 }

    private var style: BubbleStyle {
        .message(
            isOutgoing: isOutgoing,
            senderID: message.sender.value,
            coloredBubbles: coloredBubbles)
    }

    private var visualItems: [GalleryItem] {
        items.filter { $0.itemtype == .image || $0.itemtype == .video }
    }

    private var otherItems: [GalleryItem] {
        items.filter { $0.itemtype != .image && $0.itemtype != .video }
    }

    /// The caption to show, or nil when it's only the placeholder summary
    /// sent for galleries without text.
    private var visibleCaption: String? {
        caption.isEmpty || caption == GallerySummary.text(for: items.count) ? nil : caption
    }

    var body: some View {
        VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 2) {
            if !visualItems.isEmpty {
                cardStack
            }

            if !otherItems.isEmpty || visibleCaption != nil {
                bubble
            }
        }
        .quickLookPreview($quickLookURL, in: quickLookURLs)
    }

    private func selectGalleryItem(_ index: Int) {
        guard visualItems.indices.contains(index) else { return }
        withAnimation(.spring) {
            deck.select(index, count: visualItems.count)
            selectedGalleryIndex = selectedGalleryIndex == index ? nil : index
        }
    }

    private func previewGalleryItem(_ index: Int) {
        guard visualItems.indices.contains(index) else { return }
        withAnimation(.spring) {
            deck.select(index, count: visualItems.count)
            selectedGalleryIndex = index
        }
        Task { await openQuickLook(for: index) }
    }

    private func presentGalleryGrid() {
        guard visualItems.count > 1 else { return }
        timelineActions.presentGalleryGrid(
            GalleryGridPresentation(
                items: visualItems,
                selectedIndex: $selectedGalleryIndex,
                onSelect: selectGalleryItem,
                onQuickLook: previewGalleryItem
            )
        )
    }

    private func openQuickLook(for selectedIndex: Int) async {
        guard !isLoadingQuickLook, visualItems.indices.contains(selectedIndex) else { return }
        isLoadingQuickLook = true
        defer { isLoadingQuickLook = false }

        var urls: [URL] = []
        var selectedURL: URL?

        for (index, item) in visualItems.enumerated() {
            guard let download = MediaItem(galleryItem: item).download else { continue }
            do {
                let url = try await MediaFileHelper.downloadToTemporaryFile(
                    download: download, client: client)
                urls.append(url)
                if index == selectedIndex {
                    selectedURL = url
                }
            } catch {
                errorReporter.report(
                    .mediaPreviewFailed(filename: download.filename, reason: error.localizedDescription))
            }
        }

        guard let selectedURL else { return }
        NSApp.keyWindow?.makeFirstResponder(nil)
        quickLookURLs = urls
        quickLookURL = selectedURL
    }

    // MARK: - Bubble

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(otherItems.enumerated(), id: \.offset) { _, item in
                row(for: item)
            }

            if let visibleCaption {
                Text(visibleCaption)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .foregroundStyle(style.usesWhiteText ? .white : .primary)
            }
        }
        .background(style.backgroundColor)
        .clipShape(BubbleStyle.shape)
    }

    // MARK: - Card Stack

    private var cardStack: some View {
        let count = visualItems.count
        return ZStack {
            ForEach(deck.drawOrder(count: count), id: \.self) { index in
                card(for: visualItems[index], index: index, position: deck.position(of: index, count: count))
            }
        }
        .frame(width: Self.width, height: Self.cardSize + Self.fanMargin)
        .gesture(flipGesture(count: count))
        .overlay(alignment: isOutgoing ? .leading : .trailing) {
            if count > 1, showsGalleryGridButton, swipeOffset <= 0 {
                Button("Show Gallery Grid", systemImage: "square.grid.2x2") {
                    presentGalleryGrid()
                }
                .foregroundStyle(.secondary)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .help("Show Gallery Grid")
                .padding(.vertical, 8)
                .padding(isOutgoing ? .leading : .trailing, isOutgoing ? -16 : 16)
            }
        }
        .overlay(alignment: .bottom) {
            if let uploadProgress {
                ProgressView(value: uploadProgress)
                    .progressViewStyle(.linear)
                    .padding(.horizontal)
                    .accessibilityLabel("Uploading attachments")
            }
        }
    }

    private func card(for item: GalleryItem, index: Int, position: Int) -> some View {
        let isTop = position == 0
        return GalleryMediaTile(
            item: item,
            allItems: visualItems,
            size: Self.cardSize,
            isSelected: selectedGalleryIndex == index,
            onSelect: { selectGalleryItem(index) },
            onQuickLook: { previewGalleryItem(index) }
        )
            .background(.background)
            .clipShape(.rect(cornerRadius: 12))
            .shadow(radius: 2)
            .scaleEffect(GalleryDeck.scale(forPosition: position))
            .rotationEffect(
                .degrees(GalleryDeck.angle(forPosition: position) + (isTop ? dragOffset / 20 : 0))
            )
            .offset(x: GalleryDeck.offset(forPosition: position) + (isTop ? dragOffset : 0))
            .allowsHitTesting(isTop)
            .animation(.spring, value: deck)
    }

    /// Flips through the deck as you drag: every `flipDistance` points
    /// moves one card, and the top card follows the remainder. Dragging
    /// left flips forward, right flips back. Releasing snaps to the nearest card.
    private func flipGesture(count: Int) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                let start = dragStartDeck ?? deck
                dragStartDeck = start
                let steps = Int((-value.translation.width / Self.flipDistance).rounded(.towardZero))
                deck = start.moved(by: steps, count: count)
                dragOffset = value.translation.width + CGFloat(steps) * Self.flipDistance
            }
            .onEnded { value in
                let start = dragStartDeck ?? deck
                let steps = Int((-value.translation.width / Self.flipDistance).rounded())
                withAnimation(.spring) {
                    deck = start.moved(by: steps, count: count)
                    dragOffset = 0
                }
                dragStartDeck = nil
            }
    }

    // MARK: - Items

    @ViewBuilder
    private func row(for item: GalleryItem) -> some View {
        let mediaItem = MediaItem(galleryItem: item)
        if item.itemtype == .audio {
            AudioMessageView(
                item: mediaItem, senderID: message.sender.value, isOutgoing: isOutgoing)
        } else {
            FileMessageView(
                item: mediaItem, senderID: message.sender.value, isOutgoing: isOutgoing)
        }
    }
}

/// Renders one visual item in the fanned gallery stack.
struct GalleryMediaTile: View {
    let item: GalleryItem
    let allItems: [GalleryItem]
    let size: CGFloat
    let isSelected: Bool
    let onSelect: () -> Void
    let onQuickLook: () -> Void

    @ViewBuilder
    var body: some View {
        let mediaItem = MediaItem(galleryItem: item)
        if item.itemtype == .video {
            VideoMessageView(
                item: mediaItem,
                tileSize: size,
                isSelected: isSelected,
                onSelect: onSelect,
                onQuickLook: onQuickLook
            )
        } else {
            ImageMessageView(
                item: mediaItem,
                tileSize: size,
                galleryDownloads: allItems
                    .filter { $0.itemtype == .image }
                    .compactMap { MediaItem(galleryItem: $0).download },
                isSelected: isSelected,
                onSelect: onSelect,
                onQuickLook: onQuickLook
            )
        }
    }
}
