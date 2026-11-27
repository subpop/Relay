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
import LiveKit
import Testing

@testable import Relay

@Suite @MainActor
struct CallAvailabilityTests {
    @Test(arguments: [true, false])
    func callSlotInitialStateMatchesRoomEncryption(encrypted: Bool) {
        let event = RelayCallService.callSlotInitialState(encrypted: encrypted)
        #expect(event.type == "m.rtc.slot")
        #expect(event.stateKey == "m.call#room")
        let slot = RTCSlot(stateKey: event.stateKey, content: event.content)
        #expect(slot?.status == .open)
        #expect(slot?.application?.type == "m.call")
        #expect(slot?.isJoinable(inEncryptedRoom: encrypted) == true)
    }

    @Test func signedOutClientReportsUnsupported() async {
        let client = RelayClient()
        #expect(await client.callAvailability(roomId: "!room:x") == .serverUnsupported)
    }

    /// Seconds since the check, whether it found support, and whether the
    /// verdict is still usable.
    nonisolated static let freshnessCases: [(TimeInterval, Bool, Bool)] = [
        (30, false, true),
        (61, false, false),
        (30 * 60, true, true),
        (3601, true, false),
    ]

    @Test(arguments: freshnessCases)
    func serverSupportIsRecheckedSoonerWhileUnsupported(
        elapsed: TimeInterval, supported: Bool, fresh: Bool
    ) {
        let checkedAt = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(RelayCallService.supportIsFresh(
            (supported, checkedAt), now: checkedAt.addingTimeInterval(elapsed)) == fresh)
    }

    @Test func noVerdictIsNeverFresh() {
        #expect(!RelayCallService.supportIsFresh(nil, now: .now))
    }

    @Test func slotStoreAdoptsWithoutOverridingSync() async throws {
        let container = try MatrixStore.makeInMemory()
        let store = RelayRTCSlotStore(
            reader: MatrixStoreReader(modelContainer: container),
            writer: MatrixStoreWriter(modelContainer: container))
        let room = RoomId(unchecked: "!room:x")
        let open = CallApplication.openSlot(encryptedRoom: true).content
        try await store.adoptSlot(roomId: room, slotId: "m.call#room", content: open)
        try await store.adoptSlot(
            roomId: room, slotId: "m.call#room", content: ["status": .string("closed")])
        let stored = try await store.storedSlotContents(roomId: room)
        #expect(stored["m.call#room"] == open)
    }
}

@Suite @MainActor
struct CallButtonStateTests {
    nonisolated static let cases: [(RTCCallAvailability?, CallButtonState.Action)] = [
        (nil, .unavailable),
        (.available, .start),
        (.slotClosed(canOpen: true), .enableThenStart),
        (.slotClosed(canOpen: false), .unavailable),
        (.slotMisconfigured(canFix: true), .enableThenStart),
        (.slotMisconfigured(canFix: false), .unavailable),
        (.notPermitted, .unavailable),
        (.serverUnsupported, .unavailable),
    ]

    @Test(arguments: cases)
    func availabilityMapsToAction(
        availability: RTCCallAvailability?, action: CallButtonState.Action
    ) {
        let state = CallButtonState(availability)
        #expect(state.action == action)
        #expect(state.isEnabled == (action != .unavailable))
        #expect(!state.help.isEmpty)
    }

    @Test func unavailableStatesExplainThemselvesDistinctly() {
        let reasons: [RTCCallAvailability] = [
            .slotClosed(canOpen: false), .slotMisconfigured(canFix: false),
            .notPermitted, .serverUnsupported,
        ]
        let help = Set(reasons.map { CallButtonState($0).help })
        #expect(help.count == reasons.count)
    }
}

@Suite @MainActor
struct CallE2EELayoutTests {
    /// `setSenderKeyIndex` reaches LiveKit's private frame-cryptor state by
    /// reflection; if a LiveKit update moves it, key rotation silently
    /// stops applying to our media. This catches that on upgrade.
    @Test func senderKeyIndexFindsLiveKitCryptorState() {
        let provider = BaseKeyProvider(options: KeyProviderOptions(sharedKey: false))
        let manager = E2EEManager(options: EncryptionOptions(keyProvider: provider, encryptionType: .gcm))
        #expect(CallE2EE.setSenderKeyIndex(3, in: manager, localIdentity: "me"))
    }
}
