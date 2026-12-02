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
struct RelayRoomOperationsTests {
    @Test func existingDirectMessageRequiresExactlyTwoJoinedMembers() {
        let local = UserId(unchecked: "@me:example.org")
        let peer = UserId(unchecked: "@peer:example.org")
        let third = UserId(unchecked: "@third:example.org")
        var room = RelayRoom(
            roomId: RoomId(unchecked: "!dm:example.org"), displayName: "Peer")
        room.isDirect = true
        room.memberDetails = [
            local: MemberContent(membership: .join),
            peer: MemberContent(membership: .join),
        ]
        #expect(RelayRoomOperations.existingDirectRoom(
            with: peer, localUser: local, in: [room]) == room.roomId)

        room.memberDetails[third] = MemberContent(membership: .join)
        #expect(RelayRoomOperations.existingDirectRoom(
            with: peer, localUser: local, in: [room]) == nil)
        room.memberDetails[third] = MemberContent(membership: .leave)
        room.membership = .invite
        #expect(RelayRoomOperations.existingDirectRoom(
            with: peer, localUser: local, in: [room]) == nil)
    }

    @Test func roomCreationRequiresSession() async {
        let client = RelayClient()
        await #expect(throws: RelayError.self) {
            try await client.createRoom(name: "Room")
        }
        await #expect(throws: RelayError.self) {
            try await client.createDirectMessage(userId: "@peer:example.org")
        }
    }
}
