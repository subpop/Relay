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
import MatrixRTC

/// Backs MatrixRTC's slot lookups with the normalized store: slots
/// arrive through sync, and slots fetched on demand are adopted into
/// the store (never overriding synced state).
struct RelayRTCSlotStore: RTCSlotStore {
    let reader: MatrixStoreReader
    let writer: MatrixStoreWriter

    func storedSlotContents(roomId: RoomId) async throws -> [String: [String: AnyCodable]] {
        try reader.rtcSlotContents(roomId: roomId)
    }

    func adoptSlot(roomId: RoomId, slotId: String, content: [String: AnyCodable]) async throws {
        try await writer.adoptRTCSlot(roomId: roomId, slotId: slotId, content: content)
    }
}

/// Backs a MatrixRTC call's room reads with the normalized store: slots
/// through the slot loader, memberships from the sticky-event map, room
/// membership and encryption from stored state. Unknown memberships are
/// resolved with a (throttled) members refresh.
struct RelayRTCSessionSource: RTCSessionSource {
    let reader: MatrixStoreReader
    let slots: RTCSlotLoader
    let refreshMembersAction: @Sendable (RoomId) async -> Void

    func slotContents(roomId: RoomId, slotId: String) async throws -> [String: [String: AnyCodable]] {
        try await slots.slotContents(roomId: roomId, slotId: slotId)
    }

    func memberEntries(roomId: RoomId, now: Date) async throws -> [StickyMapEntry] {
        try reader.stickyMap(roomId: roomId, type: RTCIdentifier.memberEventType, now: now)
    }

    func membership(of user: UserId, in roomId: RoomId) async -> Membership? {
        (try? reader.memberContent(roomId: roomId, userId: user))?.membership
    }

    func isEncrypted(roomId: RoomId) async -> Bool {
        (try? reader.roomDetail(roomId))?.isEncrypted ?? false
    }

    func refreshMembers(roomId: RoomId) async {
        await refreshMembersAction(roomId)
    }
}
