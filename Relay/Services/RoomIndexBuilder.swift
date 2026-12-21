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
import MatrixKitSwiftData
import OSLog
import SwiftData

private nonisolated let roomIndexSignposter = OSSignposter(
    subsystem: "app.subpop.Relay.performance", category: "RoomIndex")
/// Background builder for room-list snapshots.
///
/// Owns a private `ModelContext` confined to this actor: every fetch and
/// JSON decode here runs off the main thread, keeping sync bursts and
/// room-list rebuilds from stalling UI on large stores. Callers receive
/// finished `Sendable` values and assign them on the main actor. Methods
/// are suspension-free by construction (fetch + decode + build only), so
/// the confined context never crosses a suspension point.
actor RoomIndexBuilder {
    private var context: ModelContext
    private let localUser: UserId?
    private let reader: MatrixStoreReader
    private var roomsById: [String: RelayRoom] = [:]
    private var directPeersByRoom: [RoomId: [UserId]] = [:]
    private var parentSpaceIdsByRoom: [String: Set<RoomId>] = [:]
    private var cachedSpaceChildren: [RoomId: Set<RoomId>] = [:]
    private var hasSnapshot = false

    init(container: ModelContainer, localUser: UserId?) {
        context = ModelContext(container)
        self.localUser = localUser
        reader = MatrixStoreReader(modelContainer: container, localUser: localUser)
    }

    /// Rebuild every room snapshot. Bounded queries only: full-table
    /// room/member/edge fetches (small tables) plus one newest-event row
    /// and one bounded newest-message window per room — never a full
    /// event-history scan.
    func rebuild() -> (
        joined: [RelayRoom], invited: [RelayRoom],
        spaceChildren: [RoomId: Set<RoomId>]
    ) {
        let state = roomIndexSignposter.beginInterval(
            "rebuildRoomIndex", id: roomIndexSignposter.makeSignpostID())
        let rooms = (try? context.fetch(FetchDescriptor<SDRoom>())) ?? []
        let allMembers = (try? context.fetch(FetchDescriptor<SDRoomMember>())) ?? []
        let membersByRoom = Dictionary(grouping: allMembers, by: \.roomId)
        let allEdges = (try? context.fetch(FetchDescriptor<SDRoomEdge>())) ?? []
        directPeersByRoom = (try? reader.directPeersByRoom()) ?? [:]
        cachedSpaceChildren = Self.spaceChildrenByParent(rows: rooms, edges: allEdges)
        parentSpaceIdsByRoom = Self.parentSpaceIdsByRoom(in: allEdges)
        roomsById = [:]
        roomsById.reserveCapacity(rooms.count)
        for row in rooms {
            let room = Self.relayRoom(
                row: row,
                members: membersByRoom[row.roomId] ?? [],
                parentSpaceIds: parentSpaceIdsByRoom[row.roomId] ?? [],
                newestEventId: try? newestEventId(roomId: row.roomId),
                newestMessage: newestMessage(roomId: row.roomId),
                localUser: localUser,
                directPeerIds: directPeersByRoom[RoomId(unchecked: row.roomId)] ?? [])
            if room.membership == .join || room.membership == .invite {
                roomsById[row.roomId] = room
            }
        }
        roomIndexSignposter.endInterval(
            "rebuildRoomIndex", state,
            "rooms \(rooms.count), members \(allMembers.count), edges \(allEdges.count)")
        hasSnapshot = true
        return snapshot()
    }

    /// Refresh only rooms whose persisted projection changed.
    func update(roomIds: Set<RoomId>) throws -> (
        joined: [RelayRoom], invited: [RelayRoom],
        spaceChildren: [RoomId: Set<RoomId>]
    ) {
        guard hasSnapshot else { return rebuild() }
        let state = roomIndexSignposter.beginInterval(
            "updateRoomIndex", id: roomIndexSignposter.makeSignpostID())
        var memberCount = 0
        defer {
            roomIndexSignposter.endInterval(
                "updateRoomIndex", state,
                "rooms \(roomIds.count), members \(memberCount)")
        }
        for roomId in roomIds {
            let id = roomId.value
            guard let row = try context.fetch(FetchDescriptor<SDRoom>(
                predicate: #Predicate { $0.roomId == id }
            )).first else {
                roomsById[id] = nil
                continue
            }
            let members = try context.fetch(SDRoomMember.membersDescriptor(roomId: id))
            memberCount += members.count
            let room = Self.relayRoom(
                row: row,
                members: members,
                parentSpaceIds: parentSpaceIdsByRoom[id] ?? [],
                newestEventId: try newestEventId(roomId: id),
                newestMessage: newestMessage(roomId: id),
                localUser: localUser,
                directPeerIds: directPeersByRoom[RoomId(unchecked: row.roomId)] ?? [])
            if room.membership == .join || room.membership == .invite {
                roomsById[id] = room
            } else {
                roomsById[id] = nil
            }
        }
        return snapshot()
    }

    private func snapshot() -> (
        joined: [RelayRoom], invited: [RelayRoom],
        spaceChildren: [RoomId: Set<RoomId>]
    ) {
        var joined: [RelayRoom] = []
        var invited: [RelayRoom] = []
        joined.reserveCapacity(roomsById.count)
        invited.reserveCapacity(roomsById.count)
        for room in roomsById.values {
            if room.membership == .invite {
                invited.append(room)
            } else if room.membership == .join {
                joined.append(room)
            }
        }
        return (joined, invited, cachedSpaceChildren)
    }

    /// Map one stored room and its related members to a presentation snapshot.
    static nonisolated func relayRoom(
        row: SDRoom,
        members: [SDRoomMember],
        parentSpaceIds: Set<RoomId> = [],
        newestEventId: String? = nil,
        newestMessage: MessageEvent? = nil,
        localUser: UserId? = nil,
        directPeerIds: [UserId] = []
    ) -> RelayRoom {
        var room = RelayRoom(
            roomId: RoomId(unchecked: row.roomId),
            displayName: row.roomId,
            membership: Membership(rawValue: row.membership) ?? .join,
            unreadCount: row.effectiveUnread,
            highlightCount: row.highlight,
            effectiveUnread: row.effectiveUnread,
            localUserId: localUser)
        room.name = row.name
        room.topic = row.topic
        room.avatarURL = row.avatarURL.flatMap { try? MXCURI($0) }
        room.canonicalAlias = row.canonicalAlias
        room.roomVersion = row.roomVersion
        room.firstUnreadEventId = row.firstUnreadEventId.map { EventId(unchecked: $0) }
        room.prevBatch = row.prevBatch.map { BatchToken($0) }
        room.fullyReadEventId = row.fullyRead.map { EventId(unchecked: $0) }
        room.isSpace = row.isSpace
        room.isFavourite = row.isFavourite
        room.isEncrypted = row.isEncrypted
        room.isDirect = row.isDirect
        room.successorRoomId = row.successorRoomId
        room.inviterId = row.inviterId.map { UserId(unchecked: $0) }
        room.parentSpaceIds = parentSpaceIds
        room.memberDetails = Dictionary(
            uniqueKeysWithValues: members.map {
                (UserId(unchecked: $0.userId), MemberContent(
                    membership: Membership(rawValue: $0.membership) ?? .join,
                    displayname: $0.displayname,
                    avatarUrl: $0.avatarUrl,
                    reason: $0.reason,
                    isDirect: $0.isDirect))
            })
        room.memberCount = members.count
        room.joinedMemberCount = row.joinedMemberCount
        room.directPeerId = directPeerIds.first { $0 != localUser }
        room.displayName = MatrixStoreReader.displayName(
            room: row, members: members, localUser: localUser?.value)
        if row.name == nil, let peerId = room.directPeerId {
            room.displayName = room.memberDetails[peerId]?.displayname ?? peerId.value
        }
        let decoder = JSONDecoder()
        if let data = row.pinnedEventIds,
           let ids = try? decoder.decode([String].self, from: data) {
            room.pinnedEventIds = ids
        }
        if let data = row.altAliases,
           let aliases = try? decoder.decode([String].self, from: data) {
            room.altAliases = aliases
        }
        room.newestEventId = newestEventId
        room.latestMessage = newestMessage
        return room
    }

    /// Member details for compose and the inspector, built from the store
    /// without moving profile processing onto the main actor.
    func memberDetails(roomId: String) -> [RoomMemberDetails] {
        let state = roomIndexSignposter.beginInterval(
            "memberDetailsFromStore", id: roomIndexSignposter.makeSignpostID())
        let id = roomId
        guard let room = (try? context.fetch(
            FetchDescriptor<SDRoom>(predicate: #Predicate { $0.roomId == id })
        ))?.first else {
            roomIndexSignposter.endInterval("memberDetailsFromStore", state, "no room")
            return []
        }

        let rows = (try? context.fetch(SDRoomMember.membersDescriptor(roomId: id))) ?? []
        let decoder = JSONDecoder()
        let powerLevels = room.powerLevelsContent.flatMap {
            try? decoder.decode([String: AnyCodable].self, from: $0)
        }
        let createContent = room.createEventContent.flatMap {
            try? decoder.decode([String: AnyCodable].self, from: $0)
        }
        let creatorState: (creators: Set<UserId>, infinite: Bool)
        if let sender = room.createEventSender, let createContent {
            creatorState = RoomMemberDetails.creators(
                sender: UserId(unchecked: sender), createContent: createContent)
        } else {
            creatorState = ([], false)
        }

        let members = rows.compactMap { row -> RoomMemberDetails? in
            guard row.membership == Membership.join.rawValue
                    || row.membership == Membership.invite.rawValue
            else { return nil }

            let userId = UserId(unchecked: row.userId)
            let isCreator = creatorState.creators.contains(userId)
            let level: Int
            if creatorState.infinite && isCreator {
                level = .max
            } else if let powerLevels {
                level = RoomPermissions.powerLevel(of: userId, in: powerLevels)
            } else {
                level = 0
            }
            return RoomMemberDetails(
                userId: userId,
                displayName: row.displayname,
                avatarURL: row.avatarUrl.flatMap { try? MXCURI($0) },
                role: .of(level),
                powerLevel: level,
                isCreator: isCreator)
        }.sorted {
            ($0.displayName ?? $0.userId.value)
                < ($1.displayName ?? $1.userId.value)
        }

        roomIndexSignposter.endInterval(
            "memberDetailsFromStore", state, "members \(members.count)")
        return members
    }

    /// Stored membership/profile map for timeline rendering fallbacks.
    func memberMap(roomId: String) -> [UserId: MemberContent] {
        let id = roomId
        let rows = (try? context.fetch(SDRoomMember.membersDescriptor(roomId: id))) ?? []
        return Dictionary(uniqueKeysWithValues: rows.map { row in
            (
                UserId(unchecked: row.userId),
                MemberContent(
                    membership: Membership(rawValue: row.membership) ?? .join,
                    displayname: row.displayname,
                    avatarUrl: row.avatarUrl)
            )
        })
    }

    /// Parent-to-children map for space filtering: synced state edges
    /// in both directions, plus fetched hierarchy blobs (which cover
    /// unjoined branches whose state never syncs). Pure over rows for
    /// testing.
    static func spaceChildrenByParent(
        rows: [SDRoom], edges: [SDRoomEdge]
    ) -> [RoomId: Set<RoomId>] {
        var children: [RoomId: Set<RoomId>] = [:]
        for edge in edges {
            let owner = RoomId(unchecked: edge.ownerRoomId)
            let peer = RoomId(unchecked: edge.peerRoomId)
            if edge.kind == SDEdgeKind.child.rawValue {
                children[owner, default: []].insert(peer)
            } else if edge.kind == SDEdgeKind.parent.rawValue
                || edge.kind == SDEdgeKind.canonicalParent.rawValue
            {
                children[peer, default: []].insert(owner)
            }
        }
        for row in rows {
            let owner = RoomId(unchecked: row.roomId)
            for child in row.decodedHierarchyChildren() {
                children[owner, default: []].insert(child.roomId)
                for grandchild in child.childIds {
                    children[child.roomId, default: []].insert(grandchild)
                }
            }
        }
        return children
    }

    private static func parentSpaceIdsByRoom(
        in edges: [SDRoomEdge]
    ) -> [String: Set<RoomId>] {
        var parents: [String: Set<RoomId>] = [:]
        for edge in edges {
            if edge.kind == SDEdgeKind.child.rawValue {
                parents[edge.peerRoomId, default: []]
                    .insert(RoomId(unchecked: edge.ownerRoomId))
            } else if edge.kind == SDEdgeKind.parent.rawValue
                || edge.kind == SDEdgeKind.canonicalParent.rawValue
            {
                parents[edge.ownerRoomId, default: []]
                    .insert(RoomId(unchecked: edge.peerRoomId))
            }
        }
        return parents
    }

    // MARK: - Private

    /// Newest stored event rows for a room, newest first (bounded).
    private func newestRows(
        roomId: String, messageLikeOnly: Bool, limit: Int
    ) throws -> [SDRoomEvent] {
        let id = roomId
        var descriptor: FetchDescriptor<SDRoomEvent>
        if messageLikeOnly {
            descriptor = FetchDescriptor<SDRoomEvent>(
                predicate: #Predicate { $0.roomId == id && $0.isMessageLike },
                sortBy: [
                    SortDescriptor(\.ts, order: .reverse),
                    SortDescriptor(\.eventId, order: .reverse),
                ])
        } else {
            descriptor = FetchDescriptor<SDRoomEvent>(
                predicate: #Predicate { $0.roomId == id },
                sortBy: [
                    SortDescriptor(\.ts, order: .reverse),
                    SortDescriptor(\.eventId, order: .reverse),
                ])
        }
        descriptor.fetchLimit = limit
        return try context.fetch(descriptor)
    }

    /// Newest stored event ID for optimistic-read checks.
    private func newestEventId(roomId: String) throws -> String? {
        try newestRows(roomId: roomId, messageLikeOnly: false, limit: 1).first?.eventId
    }

    /// The local user's stored reaction event for a target+key, if any.
    /// Reactions are few per room, so the type-filtered scan stays
    /// cheap; it still runs off-main with everything else here.
    func ownReactionEvent(
        roomId: String, target: EventId, key: String, sender: UserId
    ) -> EventId? {
        let id = roomId
        let reaction = EventType.reaction.rawValue
        let rows = (try? context.fetch(FetchDescriptor<SDRoomEvent>(
            predicate: #Predicate { $0.roomId == id && $0.type == reaction }))) ?? []
        let decoder = JSONDecoder()
        let events = rows.compactMap { $0.messageEvent(decoder: decoder) }
        return events.reactionEvent(target: target, key: key, sender: sender)
    }

    /// Newest non-redacted message-like event for list previews.
    /// Redactions prune the target's content, so a redacted newest
    /// message would render a blank preview; walk back over a bounded
    /// window of trailing rows to the last non-redacted one instead.
    private func newestMessage(roomId: String) -> MessageEvent? {
        let decoder = JSONDecoder()
        for row in (try? newestRows(roomId: roomId, messageLikeOnly: true, limit: 30)) ?? [] {
            if let event = row.messageEvent(decoder: decoder), !event.isRedacted {
                return event
            }
        }
        return nil
    }
}
