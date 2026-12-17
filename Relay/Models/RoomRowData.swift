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

import Foundation
import MatrixKit

/// Display-ready room row data for the sidebar.
///
/// A plain value type mapped from ``RelayRoom`` so room rows render
/// (and preview) without holding observable graph references.
struct RoomRowData: Identifiable, Hashable, Sendable {
    var id: String { roomId }
    var roomId: String
    var name: String
    var topic: String? = nil
    var avatarURL: String? = nil
    var canonicalAlias: String? = nil
    var parentSpaceIds: Set<String> = []
    var lastMessage: String? = nil
    var lastMessageAuthor: String? = nil
    var lastMessageTimestamp: Date? = nil
    var notificationCount: Int = 0
    var highlightCount: Int = 0
    var isDirect: Bool = false
    var isMuted: Bool = false
    var isFavourite: Bool = false
    var isSpace: Bool = false
    var isArchived: Bool = false
    var isPendingJoin: Bool = false

    private struct PreviewKey: Hashable {
        let body: String
        let formattedBody: String
    }

    private static let formattedPreviewCache = ParseCache<PreviewKey, String>(capacity: 256)

    /// Unread activity that specifically needs attention: a mention, `@room`
    /// ping, or keyword highlight, or any notification in a DM.
    var needsAttention: Bool {
        highlightCount > 0 || (isDirect && notificationCount > 0)
    }

    /// Map a live room, resolving the mention preview and mute state.
    /// Callers pass the effective notification mode (defaults are cheap
    /// to compute once per refresh, not per row render). Passing `client`
    /// applies its optimistic unread clear so badges drop immediately
    /// after marking read, instead of lingering on the stale synced
    /// server count.
    static func from(room: RelayRoom, isMuted: Bool, client: RelayClient? = nil) -> RoomRowData {
        let latest = room.latestMessage
        let sender = latest.map(\.sender)
        return RoomRowData(
            roomId: room.roomId.value,
            name: room.displayName,
            topic: room.topic,
            avatarURL: room.presentingAvatarURL?.value,
            canonicalAlias: room.canonicalAlias,
            parentSpaceIds: Set(room.parentSpaceIds.map(\.value)),
            lastMessage: latest.flatMap(latestPreview),
            lastMessageAuthor: sender.map { room.memberDetails[$0]?.displayname ?? $0.value },
            lastMessageTimestamp: latest?.timestamp,
            notificationCount: client?.displayUnreadCount(for: room) ?? room.unreadCount,
            highlightCount: client?.displayHighlightCount(for: room) ?? room.highlightCount,
            isDirect: room.presentsAsDirect,
            isMuted: isMuted,
            isFavourite: room.isFavourite,
            isSpace: room.isSpace,
            isArchived: room.successorRoomId != nil,
            isPendingJoin: room.isPendingJoin)
    }

    /// Room-list preview for the newest event: message bodies via msgtype,
    /// poll questions via the poll block. Anything else has no preview.
    private static func latestPreview(_ event: MessageEvent) -> String? {
        if let content = event.messageContent {
            return preview(for: content)
        }
        if EventType(rawValue: event.type) == .sticker,
           event.stickerContent != nil {
            return "Sent a sticker"
        }
        guard EventType(rawValue: event.type) == .pollStart,
            let start = event.pollStartContent
        else { return nil }
        return start.question.isEmpty ? "Poll" : start.question
    }

    /// Room-list preview text for a message. Media bodies hold the
    /// caption-or-filename, so describe them instead of showing it.
    static func preview(for content: MessageContent) -> String {
        switch content.msgtype {
        case .image: "Sent an image"
        case .video: "Sent a video"
        case .audio: "Sent an audio message"
        case .file: "Sent a file"
        case .gallery:
            content.itemtypes.map { "Sent \($0.count) attachments" } ?? "Sent a gallery"
        case .location: "Sent a location"
        case .keyVerificationRequest: "Sent a verification request"
        case .badEncrypted: "Unable to decrypt a message"
        case .emote, .notice, .text, .serverNotice, .unknown:
            previewText(body: content.body, formattedBody: content.formattedBody)
        }
    }

    /// Prefers the HTML `formatted_body`, parsed to plain text, since some
    /// clients leave markup unstripped in the plain-text `body` fallback.
    private static func previewText(body: String, formattedBody: String?) -> String {
        guard let formattedBody else { return body.strippingInlineMarkdown }
        let key = PreviewKey(body: body, formattedBody: formattedBody)
        return formattedPreviewCache.value(forKey: key) {
            guard let parsed = NSAttributedString(matrixHTML: formattedBody)?.plainTextReplacingEmoticons else {
                return body.strippingInlineMarkdown
            }
            return parsed
                .replacing("\u{FFFC}", with: "")
                .collapsingWhitespaceToSingleLine
        }
    }
}

private extension String {
    /// Collapses runs of whitespace (including newlines) into single spaces,
    /// for one-line previews of text that may contain block-level HTML output.
    var collapsingWhitespaceToSingleLine: String {
        components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// Display-ready invite row data for the sidebar.
struct InviteRowData: Identifiable, Hashable, Sendable {
    var id: String { roomId }
    var roomId: String
    var name: String
    var topic: String? = nil
    var avatarURL: String? = nil
    var inviterName: String? = nil
    var inviterUserId: String? = nil
    var inviterAvatarURL: String? = nil
    var isSpace: Bool = false

    /// Row data for an invite. With `showsAvatars` false (the account's
    /// `invite_avatars` media preview setting is off), neither the room's
    /// nor the inviter's avatar is included.
    static func from(room: RelayRoom, showsAvatars: Bool) -> InviteRowData {
        InviteRowData(
            roomId: room.roomId.value,
            name: room.displayName,
            topic: room.topic,
            avatarURL: showsAvatars ? room.presentingAvatarURL?.value : nil,
            inviterName: room.inviterName,
            inviterUserId: room.inviterId?.value,
            inviterAvatarURL: showsAvatars ? room.inviterAvatarURL?.value : nil,
            isSpace: room.isSpace)
    }
}
