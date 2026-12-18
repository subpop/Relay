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

    @Test func signedOutClientHasNoCallSetting() async {
        let client = RelayClient()
        #expect(await client.callSetting(roomId: "!room:x") == nil)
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

    nonisolated static func event(_ type: String, stateKey: String? = nil) -> MessageEvent {
        MessageEvent(
            type: type, eventId: EventId(unchecked: "$e"), sender: UserId(unchecked: "@a:x"),
            stateKey: stateKey, originServerTs: 0, content: [:])
    }

    /// Timeline events, state events, and whether the delta counts as a
    /// change to what calls depend on.
    nonisolated static let callStateCases: [([MessageEvent], [MessageEvent], Bool)] = [
        ([event("m.room.message")], [], false),
        ([event("m.reaction")], [], false),
        ([event("m.room.member", stateKey: "@other:x")], [], false),
        ([], [event("m.room.name", stateKey: "")], false),
        ([event("m.rtc.member")], [], true),
        ([event("m.rtc.slot", stateKey: "m.call#room")], [], true),
        ([], [event("m.room.power_levels", stateKey: "")], true),
        ([], [event("m.room.encryption", stateKey: "")], true),
        ([], [event("m.room.member", stateKey: "@me:x")], true),
        ([event("org.matrix.msc4075.rtc.notification")], [], true),
        ([event("org.matrix.msc4310.rtc.decline")], [], true),
    ]

    @Test(arguments: callStateCases)
    func onlyCallInputsCountAsCallStateChanges(
        timeline: [MessageEvent], state: [MessageEvent], expected: Bool
    ) {
        let delta = JoinedRoomDelta(timeline: timeline, state: state)
        #expect(RelayCallService.touchesCallState(delta, userId: UserId(unchecked: "@me:x")) == expected)
    }

    @Test func stickyMembershipsAndGapsCountAsCallStateChanges() {
        let me = UserId(unchecked: "@me:x")
        #expect(RelayCallService.touchesCallState(
            JoinedRoomDelta(sticky: [Self.event("m.rtc.member")]), userId: me))
        #expect(RelayCallService.touchesCallState(
            JoinedRoomDelta(sticky: [Self.event("org.matrix.msc4075.rtc.notification")]), userId: me))
        // A gap may have skipped state events.
        #expect(RelayCallService.touchesCallState(JoinedRoomDelta(timelineLimited: true), userId: me))
        #expect(!RelayCallService.touchesCallState(JoinedRoomDelta(), userId: me))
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
        (nil, .checking),
        (.available, .start),
        (.slotClosed(canOpen: true), .enableThenStart),
        (.slotClosed(canOpen: false), .explain),
        (.slotMisconfigured(canFix: true), .enableThenStart),
        (.slotMisconfigured(canFix: false), .explain),
        (.notPermitted, .explain),
        (.serverUnsupported, .explain),
    ]

    @Test(arguments: cases)
    func availabilityMapsToAction(
        availability: RTCCallAvailability?, action: CallButtonState.Action
    ) {
        let state = CallButtonState(availability)
        #expect(state.action == action)
        // Only the brief availability check disables the button; an
        // unavailable call stays clickable so it can explain itself.
        #expect(state.isEnabled == (action != .checking))
        #expect((state.explanation != nil) == (action == .explain))
        #expect(!state.help.isEmpty)
    }

    @Test func unavailableStatesExplainThemselvesDistinctly() {
        let reasons: [RTCCallAvailability] = [
            .slotClosed(canOpen: false), .slotMisconfigured(canFix: false),
            .notPermitted, .serverUnsupported,
        ]
        let states = reasons.map { CallButtonState($0) }
        #expect(Set(states.map(\.help)).count == reasons.count)
        #expect(Set(states.compactMap(\.explanation?.message)).count == reasons.count)
    }

    @Test func unsupportedServerIsNamedWhenKnown() {
        let named = CallButtonState(.serverUnsupported, serverName: "example.org")
        #expect(named.help.contains("example.org"))
        #expect(named.explanation?.message.contains("example.org") == true)
        let unnamed = CallButtonState(.serverUnsupported)
        #expect(unnamed.explanation?.message.isEmpty == false)
        #expect(unnamed.explanation?.title == named.explanation?.title)
    }
}

@Suite @MainActor
struct CallJoinChoiceTests {
    /// Member intents, and the media joining defaults to.
    nonisolated static let defaultCases: [([CallApplication.Intent?], CallApplication.Intent)] = [
        ([], .video),
        ([.audio], .audio),
        ([.audio, .audio], .audio),
        ([.audio, .video], .video),
        ([.audio, nil], .video),
        ([nil], .video),
    ]

    @Test(arguments: defaultCases)
    func joinsAudioOnlyWhenEveryMemberIsAudioOnly(
        intents: [CallApplication.Intent?], expected: CallApplication.Intent
    ) {
        let choice = CallJoinChoice(memberIntents: intents)
        #expect(choice.defaultIntent(preferring: .video) == expected)
        #expect(choice.isOngoing == !intents.isEmpty)
    }

    @Test(arguments: [[], [.video], [.audio, .video], [nil]] as [[CallApplication.Intent?]])
    func preferringAudioAlwaysDefaultsToAudio(intents: [CallApplication.Intent?]) {
        #expect(CallJoinChoice(memberIntents: intents).defaultIntent(preferring: .audio) == .audio)
    }

    @Test func labelsDistinguishVideoAndJoiningFromStarting() {
        let ongoing = CallJoinChoice(memberIntents: [.video])
        let new = CallJoinChoice(memberIntents: [])
        let titles = [
            ongoing.title(for: .video), ongoing.title(for: .audio),
            new.title(for: .video), new.title(for: .audio),
        ]
        #expect(Set(titles).count == titles.count)
        #expect(ongoing.title(for: .video) == "Join with Video")
    }
}

@Suite
struct CallConnectionNoticeTests {
    /// Network up, LiveKit reconnecting, recently reconnected → notice.
    nonisolated static let cases: [(Bool, Bool, Bool, CallConnectionNotice?)] = [
        (true, false, false, nil),
        (false, false, false, .offline),
        // No network outranks LiveKit's own state.
        (false, true, false, .offline),
        (true, true, false, .reconnecting),
        (true, true, true, .reconnecting),
        (true, false, true, .reconnected),
    ]

    @Test(arguments: cases)
    func mostSeriousConditionWins(
        network: Bool, reconnecting: Bool, recent: Bool, expected: CallConnectionNotice?
    ) {
        #expect(CallConnectionNotice.current(
            isNetworkConnected: network, isReconnecting: reconnecting,
            recentlyReconnected: recent) == expected)
    }

    @Test func onlyRecoveryIsNotAWarning() {
        #expect(CallConnectionNotice.offline.isWarning)
        #expect(CallConnectionNotice.rejoining.isWarning)
        #expect(CallConnectionNotice.reconnecting.isWarning)
        #expect(!CallConnectionNotice.reconnected.isWarning)
    }

    @Test func rejoiningOutranksReconnectingButNotOffline() {
        #expect(CallConnectionNotice.current(
            isNetworkConnected: true, isRejoining: true, isReconnecting: true,
            recentlyReconnected: false) == .rejoining)
        #expect(CallConnectionNotice.current(
            isNetworkConnected: false, isRejoining: true, isReconnecting: false,
            recentlyReconnected: false) == .offline)
    }
}

@Suite
struct CallReconnectPolicyTests {
    @Test func patienceScalesWithLatencyAboveAFloor() {
        // A fast network keeps the floor; a slow one waits 12 round trips.
        #expect(CallReconnectPolicy.reconnectPatience(requestTimeout: .seconds(1)) == .seconds(15))
        #expect(CallReconnectPolicy.reconnectPatience(requestTimeout: .seconds(4)) == .seconds(48))
    }

    /// Reconnecting for, request timeout, online, homeserver answered → stuck.
    nonisolated static let stuckCases: [(Duration, Duration, Bool, Bool, Bool)] = [
        (.seconds(10), .seconds(1), true, true, false),
        (.seconds(20), .seconds(1), true, true, true),
        // A slow link earns more patience.
        (.seconds(20), .seconds(4), true, true, false),
        (.seconds(50), .seconds(4), true, true, true),
        // The network has to be demonstrably back.
        (.seconds(60), .seconds(1), false, true, false),
        (.seconds(60), .seconds(1), true, false, false),
    ]

    @Test(arguments: stuckCases)
    func stuckOnlyOncePastPatienceWithTheNetworkBack(
        reconnectingFor: Duration, timeout: Duration, online: Bool, answered: Bool, expected: Bool
    ) {
        #expect(CallReconnectPolicy.isReconnectStuck(
            reconnectingFor: reconnectingFor, requestTimeout: timeout,
            isNetworkConnected: online, homeserverAnsweredSinceReconnecting: answered) == expected)
    }

    @Test func backoffDoublesFromTheTimeoutUpToACap() {
        #expect(CallReconnectPolicy.backoff(afterAttempt: 0, requestTimeout: .seconds(1)) == .seconds(1))
        #expect(CallReconnectPolicy.backoff(afterAttempt: 2, requestTimeout: .seconds(1)) == .seconds(4))
        #expect(CallReconnectPolicy.backoff(afterAttempt: 4, requestTimeout: .seconds(3)) == .seconds(30))
    }
}

@Suite
struct IncomingRingTests {
    static func ring(isDirect: Bool, intent: CallApplication.Intent) -> IncomingRing {
        IncomingRing(
            id: EventId(unchecked: "$invite"), roomId: RoomId(unchecked: "!room:x"),
            callerId: UserId(unchecked: "@alice:x"), callerName: "Alice", callerAvatarURL: "mxc://x/alice",
            roomName: "Design Team", roomAvatarURL: "mxc://x/room",
            isDirect: isDirect, intent: intent, expiresAt: .now)
    }

    @Test func directCallsShowTheCallerAndRoomCallsTheRoom() {
        let direct = Self.ring(isDirect: true, intent: .video)
        #expect(direct.title == "Alice")
        #expect(direct.avatarURL == "mxc://x/alice")
        let room = Self.ring(isDirect: false, intent: .audio)
        #expect(room.title == "Design Team")
        #expect(room.avatarURL == "mxc://x/room")
        #expect(room.subtitle.contains("Alice"))
    }

    @Test func subtitlesDistinguishMediaAndRoomKind() {
        let subtitles = [true, false].flatMap { isDirect in
            [CallApplication.Intent.video, .audio].map { Self.ring(isDirect: isDirect, intent: $0).subtitle }
        }
        #expect(Set(subtitles).count == 4)
    }
}
