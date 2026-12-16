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

/// Filters live sync messages and delivers local-notification candidates.
@MainActor
final class RelayNotificationDelivery {
    private var continuations: [AsyncStream<RelayClient.RoomMessageNotification>.Continuation] = []
    private var notifiedEventIds: Set<String> = []
    private var lastNotifiedEventTimestamp: [String: Int] = [:]

    func events() -> AsyncStream<RelayClient.RoomMessageNotification> {
        let (stream, continuation) = AsyncStream<RelayClient.RoomMessageNotification>.makeStream()
        continuations.append(continuation)
        return stream
    }

    func reset() {
        notifiedEventIds = []
        lastNotifiedEventTimestamp = [:]
    }

    func process(
        _ delta: SyncDelta,
        localUser: UserId,
        keywords: [String],
        roomForId: (RoomId) -> RelayRoom?,
        effectiveMode: (RelayRoom) async -> MatrixKit.RoomNotificationMode
    ) async {
        for (roomId, joined) in delta.joined where !joined.timeline.isEmpty {
            guard let room = roomForId(roomId) else { continue }
            for event in joined.timeline {
                if let liveEventIds = delta.liveEventIds,
                    !liveEventIds[roomId, default: []].contains(event.eventId) {
                    continue
                }
                if event.type == "m.room.encrypted" { continue }
                guard event.type == EventType.roomMessage.rawValue,
                      !event.isRedacted,
                      event.sender != localUser,
                      let content = event.messageContent,
                      !content.body.isEmpty,
                       content.relatesTo?.relType != .replacement,
                       (delta.liveEventIds != nil ||
                        event.originServerTs > lastNotifiedEventTimestamp[roomId.value, default: 0]),
                       !notifiedEventIds.contains(event.eventId.value)
                else { continue }
                let mode = await effectiveMode(room)
                guard mode != .mute else { continue }
                let mention = isMention(
                    body: content.body, mentions: content.mentions,
                    myId: localUser, keywords: keywords)
                if mode == .mentionsAndKeywordsOnly, !mention { continue }
                notifiedEventIds.insert(event.eventId.value)
                lastNotifiedEventTimestamp[roomId.value] = max(
                    lastNotifiedEventTimestamp[roomId.value, default: 0], event.originServerTs)
                let notification = RelayClient.RoomMessageNotification(
                    eventId: event.eventId.value,
                    roomId: roomId.value,
                    roomName: room.displayName,
                    authorName: room.memberDetails[event.sender]?.displayname ?? event.sender.value,
                    body: content.body,
                    isMention: mention,
                    isDirect: room.isDirect)
                for continuation in continuations {
                    continuation.yield(notification)
                }
            }
        }
    }

    private func isMention(
        body: String, mentions: Mentions?, myId: UserId, keywords: [String]
    ) -> Bool {
        if let mentions {
            if mentions.room == true { return true }
            if let userIds = mentions.userIds, userIds.contains(myId) { return true }
        }
        if body.localizedStandardContains(myId.value) { return true }
        for keyword in keywords where !keyword.isEmpty {
            if body.localizedStandardContains(keyword) { return true }
        }
        return false
    }
}
