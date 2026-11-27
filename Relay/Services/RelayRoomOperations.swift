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
import OSLog

/// Per-session room creation and space operations; observable room state stays in RelayClient.
@MainActor
final class RelayRoomOperations {
    private let client: MatrixClient

    init(client: MatrixClient) {
        self.client = client
    }

    private var localServerName: String? {
        let url = client.homeserver
        guard let host = url.host(), !host.isEmpty else { return nil }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }

    func createRoom(
        name: String, topic: String?, address: String?,
        isPublic: Bool, isEncrypted: Bool, isSpace: Bool,
        parentSpaceId: String?, isDirect: Bool,
        avatarData: Data?, avatarMimeType: String?
    ) async throws -> String {
        var request = CreateRoomRequest(
            visibility: isPublic ? .public : .private,
            name: name, topic: topic)
        var initialState: [InitialStateEvent] = []
        if let avatarData, let avatarMimeType {
            let mxc = try await client.media.upload(avatarData, mimeType: avatarMimeType)
            initialState.append(InitialStateEvent(
                type: "m.room.avatar",
                content: ["url": .string(mxc.value)]))
        }
        if isDirect {
            request.isDirect = true
        }
        if let address, isPublic {
            request.roomAliasName = address
        }
        if isSpace {
            request.creationContent = ["type": .string("m.space")]
            if parentSpaceId != nil, let via = localServerName {
                initialState.append(InitialStateEvent(
                    type: "m.space.parent",
                    content: [
                        "canonical": .bool(true),
                        "via": .array([.string(via)]),
                    ]))
            }
        } else if isEncrypted {
            initialState.append(InitialStateEvent(
                type: "m.room.encryption",
                content: ["algorithm": .string("m.megolm.v1.aes-sha2")]))
        }
        if !isSpace, !isPublic {
            // MSC4196: private rooms (preset private_chat) open the m.call
            // slot at creation, so members can call without an admin.
            initialState.append(RelayCallService.callSlotInitialState(encrypted: isEncrypted))
        }
        if !initialState.isEmpty {
            request.initialState = initialState
        }
        if !isSpace {
            // Ordinary members can publish m.call.member state to join calls.
            request.powerLevelContentOverride = [
                "events": .object(["org.matrix.msc3401.call.member": .int(0)])
            ]
        }
        let roomId = try await client.createRoom(request)
        // Creation cannot be retried if m.direct bookkeeping fails.
        if isDirect, let userId = client.userId {
            await recordDirectRoom(roomId, for: userId)
        }
        return roomId.value
    }

    func createDirectMessage(userId: String, joinedRooms: [RelayRoom]) async throws -> String {
        let peerId = UserId(unchecked: userId)
        if let selfId = client.userId,
           let existing = Self.existingDirectRoom(
               with: peerId, localUser: selfId, in: joinedRooms) {
            return existing.value
        }
        var request = CreateRoomRequest(
            visibility: .private,
            invite: [peerId],
            preset: .trustedPrivateChat,
            isDirect: true)
        request.initialState = [
            InitialStateEvent(
                type: "m.room.encryption",
                content: ["algorithm": .string("m.megolm.v1.aes-sha2")]),
            // MSC4196: trusted_private_chat rooms open the m.call slot.
            RelayCallService.callSlotInitialState(encrypted: true),
        ]
        request.powerLevelContentOverride = [
            "events": .object(["org.matrix.msc3401.call.member": .int(0)])
        ]
        let roomId = try await client.createRoom(request)
        if let selfId = client.userId {
            await recordDirectRoom(roomId, for: selfId)
        }
        return roomId.value
    }

    static func existingDirectRoom(
        with peerId: UserId, localUser: UserId, in rooms: [RelayRoom]
    ) -> RoomId? {
        let expected: Set<UserId> = [localUser, peerId]
        return rooms.first(where: { room in
            guard room.membership == .join, room.presentsAsDirect else { return false }
            let joined = Set(room.memberDetails.filter { $0.value.membership == .join }.keys)
            return joined == expected
        })?.roomId
    }

    private func recordDirectRoom(_ roomId: RoomId, for userId: UserId) async {
        do {
            try await client.accountData.setDirectRoom(roomId, for: userId, isDirect: true)
        } catch {
            RelayLog.messaging.warning(
                "m.direct record failed for \(roomId.value, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
        }
    }

    func addChildToSpace(childId: String, spaceId: String) async throws {
        try await client.spaces.addChild(
            RoomId(unchecked: childId),
            to: RoomId(unchecked: spaceId),
            via: localServerName.map { [$0] } ?? [])
    }

    func removeChildFromSpace(childId: String, spaceId: String) async throws {
        try await client.spaces.removeChild(
            RoomId(unchecked: childId), from: RoomId(unchecked: spaceId))
    }

    func spaceHierarchy(spaceId: String, since: String?) async throws -> (
        children: [SpaceChild], directChildIds: Set<String>,
        directChildren: [SpaceChildEdge], nextBatch: String?
    ) {
        let (children, direct, edges, next) = try await client.spaces.hierarchy(
            RoomId(unchecked: spaceId),
            from: since.map(BatchToken.init(_:)),
            limit: 100)
        return (children, Set(direct.map(\.value)), edges, next?.value)
    }

    func editableSpaces() async throws -> [EditableSpace] {
        try await client.spaces.editableSpaces()
    }

    func leaveCandidates(spaceId: String) async throws -> [LeaveSpaceChild] {
        try await client.spaces.leaveCandidates(spaceId: RoomId(unchecked: spaceId))
    }
}
