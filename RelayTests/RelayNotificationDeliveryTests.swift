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
import Testing

@testable import Relay

@MainActor
struct RelayNotificationDeliveryTests {
    private let roomId = RoomId(unchecked: "!room:example.org")
    private let localUser = UserId(unchecked: "@me:example.org")

    private func event(id: String, sender: String, body: String, timestamp: Int) -> MessageEvent {
        MessageEvent(
            type: "m.room.message",
            eventId: EventId(unchecked: id),
            sender: UserId(unchecked: sender),
            roomId: roomId,
            originServerTs: timestamp,
            content: ["msgtype": .string("m.text"), "body": .string(body)])
    }

    @Test(.timeLimit(.minutes(1))) func filtersOwnMessagesAndMatchesKeywords() async {
        let delivery = RelayNotificationDelivery()
        var iterator = delivery.events().makeAsyncIterator()
        let room = RelayRoom(roomId: roomId, displayName: "Test", membership: .join)
        let delta = SyncDelta(
            nextBatch: "s1",
            joined: [roomId: JoinedRoomDelta(timeline: [
                event(id: "$own", sender: localUser.value, body: "ping", timestamp: 1),
                event(id: "$other", sender: "@alice:example.org", body: "hello", timestamp: 2),
                event(id: "$mention", sender: "@alice:example.org", body: "ping", timestamp: 3),
            ])])

        await delivery.process(
            delta, localUser: localUser, keywords: ["ping"],
            roomForId: { _ in room }, effectiveMode: { _ in .mentionsAndKeywordsOnly })

        let notification = await iterator.next()
        #expect(notification?.eventId == "$mention")
        #expect(notification?.isMention == true)
        #expect(notification?.roomName == "Test")
        #expect(notification?.authorName == "@alice:example.org")
    }

    @Test(.timeLimit(.minutes(1))) func ignoresReplayedMessagesUntilReset() async {
        let delivery = RelayNotificationDelivery()
        var iterator = delivery.events().makeAsyncIterator()
        let room = RelayRoom(roomId: roomId, displayName: "Test", membership: .join)
        let delta = SyncDelta(
            nextBatch: "s1",
            joined: [roomId: JoinedRoomDelta(timeline: [
                event(id: "$first", sender: "@alice:example.org", body: "hello", timestamp: 1),
            ])])

        await delivery.process(
            delta, localUser: localUser, keywords: [],
            roomForId: { _ in room }, effectiveMode: { _ in .allMessages })
        #expect(await iterator.next()?.eventId == "$first")
        await delivery.process(
            delta, localUser: localUser, keywords: [],
            roomForId: { _ in room }, effectiveMode: { _ in .allMessages })
        delivery.reset()
        await delivery.process(
            delta, localUser: localUser, keywords: [],
            roomForId: { _ in room }, effectiveMode: { _ in .allMessages })
        #expect(await iterator.next()?.eventId == "$first")
    }

    @Test func modesFilterLiveEvents() async {
        let room = RelayRoom(roomId: roomId, displayName: "Test", membership: .join)
        let plain = event(id: "$plain", sender: "@alice:example.org", body: "hello", timestamp: 1)
        let mention = event(id: "$mention", sender: "@alice:example.org", body: "ping", timestamp: 2)
        let delta = SyncDelta(
            nextBatch: "s2", liveEventIds: [roomId: [plain.eventId, mention.eventId]],
            joined: [roomId: JoinedRoomDelta(timeline: [plain, mention])])
        for (mode, expected) in [
            (RoomNotificationMode.allMessages, ["$plain", "$mention"]),
            (.mentionsAndKeywordsOnly, ["$mention"]),
        ] {
            let delivery = RelayNotificationDelivery()
            var iterator = delivery.events().makeAsyncIterator()
            await delivery.process(
                delta, localUser: localUser, keywords: ["ping"],
                roomForId: { _ in room }, effectiveMode: { _ in mode })
            for eventId in expected {
                #expect(await iterator.next()?.eventId == eventId)
            }
        }
    }
}
