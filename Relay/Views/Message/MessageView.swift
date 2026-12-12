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

/// Renders a single chat message row with avatar, sender name, bubble content,
/// reply context, reactions, and emoji picker. This is the full "chrome" wrapper
/// around ``MessageBubbleContent``.
struct MessageView: View {
    /// The timeline message to render.
    let message: ObservableTimelineEvent

    /// Whether the message was sent by the local user.
    let isOutgoing: Bool

    /// Whether this message is the last in a consecutive group from the same sender.
    /// Controls avatar visibility.
    var isLastInGroup: Bool = true

    /// Whether to display the sender's name above the bubble (for the first message in a group).
    var showSenderName: Bool = false

    /// Whether the replied-to message is immediately above this one in the
    /// timeline, allowing the reply preview bubble to be omitted.
    var replyIsAdjacentAbove: Bool = false

    /// Whether to show URL previews for text messages that contain a link.
    var showURLPreviews: Bool = false

    /// Whether to show the gallery grid control in gallery messages.
    var showsGalleryGridButton = true

    /// Upload progress (0 to 1) when this message is a locally-staged
    /// attachment still uploading, or nil otherwise.
    var uploadProgress: Double? = nil

    /// Diagnostic information when this encrypted event cannot be decrypted.
    var decryptionFailure: RoomCrypto.DecryptionFailure? = nil

    /// Reports the bubble's global frame as it changes, so the enclosing row
    /// can anchor the reaction picker to the precise bubble (not the whole
    /// row, which would include the avatar gutter).
    var onBubbleFrameChange: ((CGRect) -> Void)? = nil

    /// Whether the reply-to message is adjacent above *and* on the same side
    /// (both incoming or both outgoing). Only in this case can we skip the
    /// preview bubble, since the user can see the original directly above.
    private var replyIsAdjacentSameSide: Bool {
        guard replyIsAdjacentAbove, let reply = message.reply else { return false }
        let replyIsOutgoing = actions.currentUserID != nil
            && reply.senderID.value == actions.currentUserID
        return isOutgoing == replyIsOutgoing
    }

    @AppStorage("appearance.coloredBubbles") private var coloredBubbles = false
    @Environment(\.timelineActions) private var actions
    @Environment(\.swipeOffset) private var swipeOffset
    @Environment(\.swipeIsLocked) private var swipeIsLocked
    @State private var bubbleFrame: CGRect = .zero
    @State private var senderNameWidth: CGFloat = 0
    @State private var reactionBadgeWidth: CGFloat = 0

    /// How far the reaction control extends past the bubble's trailing edge
    /// (see ``MessageReactionBadges``).
    private static let reactionOverhang: CGFloat = 8

    /// Whether the collapsed reaction control would cover the sender name,
    /// in which case the name is lifted above the control instead.
    private var reactionsOverlapSenderName: Bool {
        isSenderNameVisible && !message.reactions.isEmpty
            && senderNameWidth > bubbleFrame.width + Self.reactionOverhang - reactionBadgeWidth
    }

    /// Whether the message is a Matrix emote.
    private var isEmote: Bool {
        if case .emote = message.kind { return true }
        return false
    }

    /// Whether a sender name is displayed above the bubble.
    private var isSenderNameVisible: Bool {
        showSenderName && !isOutgoing && !isEmote
    }

    private var canSaveMedia: Bool {
        switch message.kind {
        case .image, .video:
            return message.mediaDownload != nil
        case .gallery(_, let items):
            return items.contains {
                ($0.itemtype == .image || $0.itemtype == .video)
                    && MediaItem(galleryItem: $0).download != nil
            }
        default:
            return false
        }
    }

    private var saveMediaLabel: String {
        switch message.kind {
        case .video:
            return "Save video"
        case .gallery:
            return "Save gallery"
        default:
            return "Save image"
        }
    }

    /// Whether reaction badges overlap the top edge, requiring extra top
    /// padding to avoid covering the content above. The padding goes directly
    /// above the bubble, or above the sender name when one is shown so the
    /// badges layer over the name's row without moving the name.
    private var hasTopOverlay: Bool {
        !message.reactions.isEmpty
    }

    var body: some View {
        bubbleContent
            .offset(x: swipeOffset)
            .frame(maxWidth: .infinity, alignment: isOutgoing ? .trailing : .leading)
    }

    // MARK: - Bubble Content

    /// The avatar, sender name, and message bubble — everything that slides
    /// right during a swipe-to-reply gesture.
    private var bubbleContent: some View {
        VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 2) {
            HStack(alignment: !isOutgoing && isEmote ? .center : .bottom, spacing: 6) {
                if !isOutgoing {
                    if isEmote {
                        Image(systemName: "bubble.left")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                            .frame(width: 28)
                            .accessibilityHidden(true)
                    } else if isLastInGroup {
                        AvatarView(
                            name: message.displayName,
                            mxcURL: message.senderAvatarURL?.value,
                            size: 28,
                            colorID: message.sender.value
                        )
                        .onTapGesture(count: 2) { actions.avatarDoubleTap(message) }
                    } else {
                        Spacer()
                            .frame(width: 28)
                    }
                }

                VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 1) {
                    if message.reply != nil {
                        if !replyIsAdjacentSameSide, let reply = message.reply {
                            ReplyPreviewBubble(reply: reply)
                        }

                        HStack(spacing: 0) {
                            if isOutgoing {
                                Spacer(minLength: 0)
                            }
                            Rectangle()
                                .fill(Color(.separatorColor))
                                .frame(width: 2, height: replyIsAdjacentSameSide ? 12 : 24)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 2)
                            if !isOutgoing {
                                Spacer(minLength: 0)
                            }
                        }
                    }

                    if isSenderNameVisible {
                        Text(message.displayName)
                            .scaledChromeFont(.caption1, weight: .medium)
                            .foregroundStyle(.secondary)
                            .padding(.leading, BubbleStyle.horizontalPadding)
                            .onGeometryChange(for: CGFloat.self) { proxy in
                                proxy.size.width
                            } action: { width in
                                senderNameWidth = width
                            }
                            .padding(.bottom, reactionsOverlapSenderName ? 16 : 2)
                            .padding(.top, hasTopOverlay ? 11 : 0)
                    }

                    messageBubble
                }
                .frame(maxWidth: 500, alignment: isOutgoing ? .trailing : .leading)
            }
        }
    }

    // MARK: - Message Bubble

    /// The main message bubble with reaction badges, swipe action, and
    /// geometry tracking.
    private var messageBubble: some View {
        MessageBubbleContent(
            message: message,
            isOutgoing: isOutgoing,
            showURLPreviews: showURLPreviews,
            showsGalleryGridButton: showsGalleryGridButton,
            uploadProgress: uploadProgress,
            decryptionFailure: decryptionFailure,
            onPresentReactionPicker: {
                presentReactionPickerForBubble()
            }
        )
        .overlay(alignment: .leading) {
            if swipeOffset > 0 {
                swipeActionBar
                    .opacity(min(swipeOffset / 60, 1.0))
                    .offset(x: -swipeOffset)
            }
        }
        .overlay(alignment: isOutgoing ? .topLeading : .topTrailing) {
            if !message.reactions.isEmpty {
                MessageReactionBadges(
                    reactions: message.reactionGroups,
                    isOutgoing: isOutgoing,
                    coloredBubbles: coloredBubbles,
                    canSendReactions: actions.permissions?.canSendReactions ?? true,
                    canSendRedactions: actions.permissions?.canSendRedactions ?? true,
                    onToggle: { key in actions.toggleReaction(message.eventId.value, key) },
                    onCollapsedWidthChange: { reactionBadgeWidth = $0 }
                )
            }
        }
        .padding(.top, hasTopOverlay && !isSenderNameVisible ? 18 : 0)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { newFrame in
            bubbleFrame = newFrame
            // Keep an open reaction picker anchored to this bubble across
            // layout changes (the timeline ignores this unless this message's
            // picker is currently open).
            actions.updateReactionPickerFrame(message.eventId.value, newFrame)
            // Report the precise bubble frame up so the row can present the
            // context-menu picker against the bubble, not the whole row.
            onBubbleFrameChange?(newFrame)
        }
        .onLongPressGesture {
            presentReactionPickerForBubble()
        }
    }

    // MARK: - Reaction Picker

    /// Presents the reaction picker overlay for this message's bubble.
    private func presentReactionPickerForBubble() {
        guard actions.permissions?.canSendReactions ?? true else { return }
        actions.presentReactionPicker(message.eventId.value, bubbleFrame, isOutgoing)
    }

    // MARK: - Swipe Action Bar

    /// Reply and save actions revealed behind the bubble during a swipe.
    /// Placed as an overlay on `MessageBubbleContent` so the icons align with
    /// the bubble's actual leading edge regardless of message width.
    @ViewBuilder
    private var swipeActionBar: some View {
        let canReply = actions.permissions?.canSendMessages ?? true
        if canReply || canSaveMedia {
            let longSwipeProgress = max(0, min((swipeOffset - 100) / 20, 1.0))
            let replyScale = 1.0 + longSwipeProgress * 0.8

            HStack(spacing: 12) {
                if canReply {
                    Button("Reply", systemImage: "arrowshape.turn.up.left.fill") {
                        actions.reply(message)
                    }
                    .labelStyle(.iconOnly)
                    .scaleEffect(replyScale)
                    .foregroundStyle(longSwipeProgress > 0 ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .allowsHitTesting(swipeIsLocked)
                }

                if canSaveMedia {
                    Button(saveMediaLabel, systemImage: "square.and.arrow.down") {
                        actions.contextAction(.saveMedia(message))
                    }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .allowsHitTesting(swipeIsLocked)
                }
            }
            .font(.title3)
            .buttonStyle(.plain)
        }
    }
}

// MARK: - Previews

#Preview("Conversation") {
    VStack(spacing: 2) {
        MessageView(
            message: PreviewFixtures.event(
                "1", sender: "@alice:matrix.org", displayName: "Alice",
                body: "Hey, check out **this link**: https://matrix.org",
                minutesAgo: 2
            ),
            isOutgoing: false,
            showSenderName: true
        )
        MessageView(
            message: PreviewFixtures.event(
                "1b", sender: "@alice:matrix.org", displayName: "Alice",
                body: "It supports *italic*, **bold**, and `code`!",
                minutesAgo: 1.8,
                reactions: ["❤️": ["@me:matrix.org"], "🤖": ["@bob:matrix.org"]],
                ownReactions: ["❤️"]
            ),
            isOutgoing: false
        )
        MessageView(
            message: PreviewFixtures.event(
                "2", sender: "@me:matrix.org",
                body: "Nice — I'll take a look.",
                minutesAgo: 1,
                reply: PreviewFixtures.reply(
                    "1", sender: "@alice:matrix.org", displayName: "Alice",
                    body: "Hey, check out **this link**: https://matrix.org")
            ),
            isOutgoing: true
        )
        MessageView(
            message: PreviewFixtures.event(
                "3", sender: "@bob:matrix.org", displayName: "Bob",
                body: "Hey @me:matrix.org, can you review the PR when you get a chance?",
                minutesAgo: 0.5, isHighlighted: true,
                reply: PreviewFixtures.reply(
                    "2", sender: "@me:matrix.org", displayName: "Me",
                    body: "Nice — I'll take a look.")
            ),
            isOutgoing: false,
            showSenderName: true
        )
    }
    .environment(\.timelineActions, TimelineActions(currentUserID: "@me:matrix.org"))
    .environment(PreviewFixtures.previewClient())
    .padding()
    .frame(width: 500)
}

#Preview("Image Message") {
    VStack(spacing: 6) {
        MessageView(
            message: PreviewFixtures.event(
                "img1", sender: "@alice:matrix.org", displayName: "Alice",
                body: "photo.jpg",
                kind: .image(
                    body: "photo.jpg", url: "mxc://matrix.org/example",
                    info: MediaInfo(mimeType: "image/jpeg", width: 800, height: 600))
            ),
            isOutgoing: false,
            showSenderName: true
        )
        MessageView(
            message: PreviewFixtures.event(
                "img2", sender: "@me:matrix.org",
                body: "screenshot.png",
                kind: .image(
                    body: "screenshot.png", url: "mxc://matrix.org/example2",
                    info: MediaInfo(mimeType: "image/png", width: 400, height: 700))
            ),
            isOutgoing: true
        )
    }
    .environment(PreviewFixtures.previewClient())
    .padding()
    .frame(width: 500)
}

#Preview("Emoji-Only Messages") {
    VStack(spacing: 2) {
        MessageView(
            message: PreviewFixtures.event(
                "e1", sender: "@alice:matrix.org", displayName: "Alice",
                body: "👋", minutesAgo: 1
            ),
            isOutgoing: false,
            showSenderName: true
        )
        MessageView(
            message: PreviewFixtures.event(
                "e2", sender: "@me:matrix.org",
                body: "❤️🔥🎉", minutesAgo: 0.5
            ),
            isOutgoing: true
        )
        MessageView(
            message: PreviewFixtures.event(
                "e3", sender: "@alice:matrix.org", displayName: "Alice",
                body: "🎉", minutesAgo: 0.25, formattedBody: "<p>🎉</p>"
            ),
            isOutgoing: false
        )
    }
    .environment(PreviewFixtures.previewClient())
    .padding()
    .frame(width: 500)
}

#Preview("Special Types") {
    VStack(spacing: 6) {
        MessageView(
            message: PreviewFixtures.event(
                "d1", sender: "@mod:matrix.org", displayName: "Moderator",
                body: "This message was deleted", kind: .redacted
            ),
            isOutgoing: false,
            showSenderName: true
        )
        MessageView(
            message: PreviewFixtures.event(
                "v1", sender: "@alice:matrix.org", displayName: "Alice",
                body: "vacation.mp4",
                kind: .video(
                    body: "vacation.mp4", url: "mxc://matrix.org/video1",
                    info: MediaInfo(
                        mimeType: "video/mp4", width: 1920, height: 1080,
                        duration: 127_000))
            ),
            isOutgoing: false,
            showSenderName: true
        )
        MessageView(
            message: PreviewFixtures.event(
                "a1", sender: "@bob:matrix.org", displayName: "Bob",
                body: "voice-note.ogg",
                kind: .audio(
                    body: "voice-note.ogg", url: "mxc://matrix.org/audio1",
                    info: MediaInfo(
                        mimeType: "audio/ogg", size: 245_000, duration: 42_000))
            ),
            isOutgoing: false,
            showSenderName: true
        )
        MessageView(
            message: PreviewFixtures.event(
                "f1", sender: "@me:matrix.org",
                body: "File",
                kind: .file(
                    body: "File", url: "mxc://matrix.org/file1",
                    info: MediaInfo(mimeType: "application/octet-stream"))
            ),
            isOutgoing: true
        )
        MessageView(
            message: PreviewFixtures.event(
                "em1", sender: "@alice:matrix.org", displayName: "Alice",
                body: "waves hello", kind: .emote(body: "waves hello")
            ),
            isOutgoing: false,
            showSenderName: true
        )
    }
    .environment(PreviewFixtures.previewClient())
    .padding()
    .frame(width: 500)
}
