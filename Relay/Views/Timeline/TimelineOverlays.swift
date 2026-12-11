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

import MatrixKit
import SwiftUI

/// Groups the three `@State` properties that describe the currently open
/// reaction picker into a single value, reducing the number of independent
/// `@State` declarations in ``TimelineView``.
struct ReactionPickerState: Equatable {
    /// The event ID of the message whose reaction picker is open, or `nil`.
    var messageId: String?
    /// The global-coordinate frame of the bubble the picker is anchored to.
    var bubbleFrame: CGRect = .zero
    /// Whether the anchored message is outgoing (determines picker alignment).
    var isOutgoing = false
}

/// The reply full-screen preview overlay shown when the compose bar is in
/// reply mode. Tapping the backdrop dismisses the preview.
struct ReplyPreviewOverlay: View {
    let compose: ComposeViewModel
    let actions: TimelineActions
    let readOnly: Bool

    var body: some View {
        if !readOnly, let reply = compose.replyingTo {
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation(.spring(duration: 0.35, bounce: 0.15)) {
                            compose.cancelReply()
                        }
                    }

                MessageView(
                    message: reply,
                    isOutgoing: reply.sender.value == actions.currentUserID,
                    isLastInGroup: true,
                    showSenderName: reply.sender.value != actions.currentUserID,
                    showsGalleryGridButton: false
                )
                .environment(\.timelineActions, actions)
                .allowsHitTesting(false)
                .padding(.horizontal, 16)
            }
            .transition(.opacity)
        }
    }
}

/// The file drop target overlay shown when files are dragged over the timeline.
struct DropTargetOverlay: View {
    let readOnly: Bool
    let isTargeted: Bool

    var body: some View {
        if !readOnly, isTargeted {
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea()

                VStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("Drop files to attach")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }
            }
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }
}

/// Displays a gallery's visual media over the room pane.
struct GalleryGridOverlay: View {
    let presentation: GalleryGridPresentation
    let onDismiss: () -> Void

    private static let spacing: CGFloat = 12
    private static let inset: CGFloat = 24

    var body: some View {
        GeometryReader { proxy in
            let availableSize = CGSize(
                width: max(0, proxy.size.width - Self.inset * 2),
                height: max(0, proxy.size.height - Self.inset * 2)
            )
            let layout = GalleryGridLayout.fitting(
                count: presentation.items.count,
                in: availableSize,
                spacing: Self.spacing
            )
            let columns = Array(
                repeating: GridItem(.fixed(layout.itemSize), spacing: Self.spacing),
                count: layout.columns
            )

            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea()

                Button(action: onDismiss) {
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Gallery Grid")

                ScrollView {
                    LazyVGrid(columns: columns, spacing: Self.spacing) {
                        ForEach(presentation.items.indices, id: \.self) { index in
                            GalleryMediaTile(
                                item: presentation.items[index],
                                allItems: presentation.items,
                                size: layout.itemSize,
                                isSelected: presentation.selectedIndex.wrappedValue == index,
                                onSelect: { presentation.onSelect(index) },
                                onQuickLook: {
                                    onDismiss()
                                    presentation.onQuickLook(index)
                                }
                            )
                            .background(.thickMaterial)
                            .clipShape(.rect(cornerRadius: 10))
                        }
                    }
                }
                .scrollIndicators(.visible)
                .frame(
                    width: layout.gridSize.width,
                    height: min(layout.gridSize.height, availableSize.height)
                )
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("Close Gallery Grid", systemImage: "xmark", action: onDismiss)
                    .keyboardShortcut(.cancelAction)
                    .help("Close Gallery Grid")
            }
        }
        .transition(.opacity)
    }
}

/// The reaction picker overlay, shown anchored to a message bubble.
struct TimelineReactionPickerOverlay: View {
    @Binding var state: ReactionPickerState
    let actions: TimelineActions

    var body: some View {
        if state.messageId != nil {
            ReactionPickerOverlay(
                bubbleFrame: state.bubbleFrame,
                isOutgoing: state.isOutgoing,
                onSelect: { emoji in
                    if let messageId = state.messageId {
                        actions.toggleReaction(messageId, emoji)
                    }
                },
                onDismiss: {
                    withAnimation(.easeOut(duration: 0.15)) {
                        state.messageId = nil
                    }
                }
            )
        }
    }
}
