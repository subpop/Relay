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
import OSLog

/// MatrixRTC call support for one signed-in session: whether calls can
/// start or be joined in a room, backed by the normalized store's slots.
/// Observable call state is published by `RelayClient`, not kept here.
@MainActor
final class RelayCallService {
    private let client: MatrixClient
    /// Slot lookups: stored slots, fetched once from the server when an
    /// older store never recorded them. Nil until the store opens.
    private var slotLoader: RTCSlotLoader?
    /// Capabilities for MatrixRTC support checks, fetched once per session.
    private var capabilities: ServerCapabilities?

    init(client: MatrixClient) {
        self.client = client
    }

    /// Start reading slots from the session's store.
    func attachStore(reader: MatrixStoreReader, writer: MatrixStoreWriter) {
        slotLoader = RTCSlotLoader(
            roomState: client.roomState,
            store: RelayRTCSlotStore(reader: reader, writer: writer))
    }

    /// Stop reading slots after the store is discarded.
    func detachStore() {
        slotLoader = nil
    }

    /// The open `m.call#room` slot for `initial_state` (MSC4196), with
    /// per-member encryption exactly when the room is encrypted.
    static func callSlotInitialState(encrypted: Bool) -> InitialStateEvent {
        let slot = CallApplication.openSlot(encryptedRoom: encrypted)
        return InitialStateEvent(
            type: RTCIdentifier.slotEventType, stateKey: slot.slotId, content: slot.content)
    }

    /// Whether a call can be started or joined in `roomId`, and why not:
    /// server support, the room's `m.call` slot, and the local user's
    /// permissions. Fetches the slot once if an older store never saw it.
    func callAvailability(
        roomId: RoomId, reader: MatrixStoreReader?, roomIsEncrypted: Bool
    ) async -> RTCCallAvailability {
        guard let userId = client.userId, let slotLoader else { return .serverUnsupported }
        if capabilities == nil {
            capabilities = try? await client.auth.capabilities()
        }
        let slotId = CallApplication.slotId
        let contents: [String: [String: AnyCodable]]
        do {
            contents = try await slotLoader.slotContents(roomId: roomId, slotId: slotId)
        } catch {
            RelayLog.calls.warning(
                "Call slot lookup failed room=\(roomId.value, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            contents = (try? reader?.rtcSlotContents(roomId: roomId)) ?? [:]
        }
        let state = try? reader?.roomStateSummary(roomId)
        func check(_ rule: (UserId, [String: AnyCodable]?, UserId?, [String: AnyCodable]?) -> Bool) -> Bool {
            rule(userId, state?.powerLevels, state?.createEventSender, state?.createEventContent)
        }
        return RTCCallAvailability.evaluate(
            serverSupported: RTCServerSupport.isSupported(
                versions: client.serverVersions, capabilities: capabilities),
            slot: contents[slotId].flatMap { RTCSlot(stateKey: slotId, content: $0) },
            roomIsEncrypted: roomIsEncrypted,
            canOpenSlot: check(RTCPermissions.canOpenSlot),
            canJoin: check(RTCPermissions.canJoin))
    }
}
