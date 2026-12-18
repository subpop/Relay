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
    /// Records slots this client sends ahead of their sync echo.
    private var writer: MatrixStoreWriter?
    private var reader: MatrixStoreReader?
    /// The call in progress, refreshed after each sync touching its room
    /// so memberships, slots, and keys stay current.
    private var activeCall: (roomId: RoomId, coordinator: RTCCallCoordinator)?
    /// The last MatrixRTC server-support verdict and when it was reached.
    /// Rechecked on demand (see `supportIsFresh`), so a homeserver that
    /// gains support while Relay runs is noticed without a relaunch.
    private var support: (supported: Bool, checkedAt: Date)?
    /// The support check in flight, shared so concurrent availability
    /// checks issue one `/versions` + capabilities pair, not one each.
    private var supportCheck: Task<Bool, Never>?
    /// Called when the server-support verdict changes.
    private let onSupportChange: @MainActor () -> Void

    init(client: MatrixClient, onSupportChange: @escaping @MainActor () -> Void) {
        self.client = client
        self.onSupportChange = onSupportChange
    }

    /// Start reading slots from the session's store.
    func attachStore(reader: MatrixStoreReader, writer: MatrixStoreWriter) {
        self.writer = writer
        self.reader = reader
        slotLoader = RTCSlotLoader(
            roomState: client.roomState,
            store: RelayRTCSlotStore(reader: reader, writer: writer))
    }

    /// Stop reading slots after the store is discarded, and forget the
    /// server-support verdict.
    func detachStore() {
        slotLoader = nil
        writer = nil
        reader = nil
        stop()
    }

    /// Cancel in-flight work when the session ends.
    func stop() {
        activeCall = nil
        support = nil
        supportCheck?.cancel()
        supportCheck = nil
    }

    /// The open `m.call#room` slot for `initial_state` (MSC4196), with
    /// per-member encryption exactly when the room is encrypted.
    static func callSlotInitialState(encrypted: Bool) -> InitialStateEvent {
        let slot = CallApplication.openSlot(encryptedRoom: encrypted)
        return InitialStateEvent(
            type: RTCIdentifier.slotEventType, stateKey: slot.slotId, content: slot.content)
    }

    /// A coordinator for a MatrixRTC call in `roomId`, over the
    /// normalized store (slots via the slot loader, memberships from the
    /// sticky-event map, room membership and encryption from stored
    /// state), with timings capped by the server's delayed-event limit.
    /// It becomes the active call, refreshed by `refreshActiveCall`.
    func makeCoordinator(
        roomId: RoomId, application: CallApplication,
        refreshMembers: @escaping @Sendable (RoomId) async -> Void
    ) async throws -> RTCCallCoordinator {
        guard let userId = client.userId, let reader, let slotLoader else {
            throw RelayError.notLoggedIn
        }
        let maxDelayMs = (try? await client.auth.capabilities())?.delayedEvents?.maxDelayMs
        let source = RelayRTCSessionSource(
            reader: reader, slots: slotLoader, refreshMembersAction: refreshMembers)
        let coordinator = RTCCallCoordinator(
            client: client,
            configuration: .init(
                roomId: roomId, ownUserId: userId, application: application,
                membershipTiming: .capped(maxDelayMs: maxDelayMs),
                delegatedLeaveDelayMs: RTCSlotMembership.Delegation.cappedDelay(maxDelayMs: maxDelayMs)),
            source: source)
        activeCall = (roomId, coordinator)
        return coordinator
    }

    /// Who is already in `roomId`'s call, from stored state and the
    /// `m.rtc.member` sticky map. Members with unknown room membership
    /// are left out.
    func callJoinChoice(roomId: RoomId, roomIsEncrypted: Bool) async -> CallJoinChoice {
        guard let reader, let slotLoader,
              let slots = try? await slotLoader.slotContents(roomId: roomId, slotId: CallApplication.slotId),
              let entries = try? reader.stickyMap(
                  roomId: roomId, type: RTCIdentifier.memberEventType, now: .now)
        else { return CallJoinChoice(memberIntents: []) }
        let session = RTCSessionResolver.resolve(
            slotId: CallApplication.slotId, slotContents: slots, memberEntries: entries,
            membership: { (try? reader.memberContent(roomId: roomId, userId: $0))?.membership },
            roomIsEncrypted: roomIsEncrypted, now: .now)
        return CallJoinChoice(memberIntents: session.members.map {
            $0.member.application.flatMap(CallApplication.init)?.intent
        })
    }

    /// The room of the call in progress, if any.
    var activeCallRoomId: RoomId? { activeCall?.roomId }

    /// Forget the active call in `roomId` once it ends.
    func endCall(roomId: RoomId) {
        if activeCall?.roomId == roomId { activeCall = nil }
    }

    /// Refresh the active call when a sync touched its room.
    func refreshActiveCall(changedRooms: some Collection<RoomId>) {
        guard let activeCall, changedRooms.contains(activeCall.roomId) else { return }
        Task { await activeCall.coordinator.refresh() }
    }

    /// Enable calls in `roomId` by opening its `m.call#room` slot, with
    /// per-member encryption exactly when the room is encrypted. Also
    /// repairs a slot whose encryption no longer matches the room.
    /// Requires permission to send `m.rtc.slot` state.
    func openCallSlot(roomId: RoomId, roomIsEncrypted: Bool) async throws {
        let slot = CallApplication.openSlot(encryptedRoom: roomIsEncrypted)
        try await client.roomState.sendStateEvent(
            roomId, type: RTCIdentifier.slotEventType, stateKey: slot.slotId,
            content: slot.content)
        // Reads see the open slot before its sync echo arrives.
        try? await writer?.recordSentRTCSlot(
            roomId: roomId, slotId: slot.slotId, content: slot.content)
    }

    /// Turn calls off in `roomId` by closing its `m.call#room` slot.
    /// The application stays in the content, which MSC4143 allows to
    /// simplify reopening. Clients must then treat the slot's members as
    /// not joined, and each member's client should send an `m.rtc.member`
    /// leave (MatrixKit does, with `slot_closed`). Requires permission to
    /// send `m.rtc.slot` state.
    func closeCallSlot(roomId: RoomId, roomIsEncrypted: Bool) async throws {
        var slot = CallApplication.openSlot(encryptedRoom: roomIsEncrypted)
        slot.status = .closed
        try await client.roomState.sendStateEvent(
            roomId, type: RTCIdentifier.slotEventType, stateKey: slot.slotId,
            content: slot.content)
        // Reads see the closed slot before its sync echo arrives.
        try? await writer?.recordSentRTCSlot(
            roomId: roomId, slotId: slot.slotId, content: slot.content)
    }

    /// How long a MatrixRTC support verdict stands: a minute while the
    /// server lacks support (or the check failed), so an upgrade or a
    /// recovered network is picked up quickly; an hour once supported.
    nonisolated static let supportRecheck: (unsupported: TimeInterval, supported: TimeInterval)
        = (60, 3600)

    /// Whether a cached verdict can still be used at `now`.
    nonisolated static func supportIsFresh(
        _ cached: (supported: Bool, checkedAt: Date)?, now: Date
    ) -> Bool {
        guard let cached else { return false }
        let lifetime = cached.supported ? supportRecheck.supported : supportRecheck.unsupported
        return now.timeIntervalSince(cached.checkedAt) < lifetime
    }

    /// Whether the homeserver supports stable MatrixRTC, refetching
    /// `/versions` and capabilities together when the cached verdict is
    /// stale. Either fetch failing reads as unsupported, rechecked soon.
    /// Requests happen only here, on demand: at most one pair per minute
    /// while unsupported and one per hour while supported, however many
    /// callers ask at once.
    private func serverSupported() async -> Bool {
        if Self.supportIsFresh(support, now: .now), let support {
            return support.supported
        }
        if let supportCheck {
            return await supportCheck.value
        }
        let client = client
        let check = Task { @MainActor in
            async let capabilities = try? client.auth.capabilities()
            let versions = await client.refreshServerVersions()
            return RTCServerSupport.isSupported(
                versions: versions, capabilities: await capabilities)
        }
        supportCheck = check
        let supported = await check.value
        // `stop()` during the check cleared the shared task; don't record
        // a verdict for a session that has ended.
        if supportCheck == check {
            if let previous = support, previous.supported != supported {
                onSupportChange()
            }
            support = (supported, .now)
            supportCheck = nil
        }
        return supported
    }

    /// Refresh a stale support verdict in the background, so a homeserver
    /// that gains or loses MatrixRTC while Relay runs is noticed without
    /// views polling. Only once something has asked for the verdict.
    func refreshStaleSupport() {
        guard let support, supportCheck == nil, !Self.supportIsFresh(support, now: .now)
        else { return }
        Task { _ = await serverSupported() }
    }

    /// Whether a joined room's sync delta touches what call availability
    /// depends on. A limited timeline may have skipped state, so it counts.
    nonisolated static func touchesCallState(_ room: JoinedRoomDelta, userId: UserId?) -> Bool {
        if room.timelineLimited { return true }
        let stickyCallTypes: Set = [
            RTCIdentifier.memberEventType, RTCRinging.inviteEventType, RTCRinging.declineEventType,
        ]
        if room.sticky.contains(where: { stickyCallTypes.contains($0.type) }) { return true }
        return (room.state + room.timeline).contains { event in
            switch event.type {
            case RTCIdentifier.slotEventType, RTCIdentifier.memberEventType,
                 RTCRinging.inviteEventType, RTCRinging.declineEventType,
                 EventType.roomPowerLevels.rawValue, EventType.roomEncryption.rawValue:
                true
            case EventType.roomMember.rawValue:
                event.stateKey != nil && event.stateKey == userId?.value
            default:
                false
            }
        }
    }

    /// Whether the homeserver supports stable MatrixRTC (see
    /// `serverSupported`).
    func isServerSupported() async -> Bool {
        await serverSupported()
    }

    /// The newest call invite ringing the local user in `room` (MSC4075),
    /// skipping invites in `excluding`; nil when none is active.
    func incomingRing(in room: RelayRoom, excluding: Set<EventId>, now: Date) -> IncomingRing? {
        guard let userId = client.userId, let reader, room.membership == .join else { return nil }
        let roomId = room.roomId
        let members = (try? reader.stickyMap(
            roomId: roomId, type: RTCIdentifier.memberEventType, now: now)) ?? []
        let state = try? reader.roomStateSummary(roomId)
        let invites = RTCInviteResolver.activeInvites(
            for: userId,
            inviteEntries: (try? reader.stickyMap(
                roomId: roomId, type: RTCRinging.inviteEventType, now: now)) ?? [],
            memberEntries: members,
            declines: ((try? reader.stickyMap(
                roomId: roomId, type: RTCRinging.declineEventType, now: now)) ?? []).map(\.event),
            slotContents: (try? reader.rtcSlotContents(roomId: roomId)) ?? [:],
            canNotifyRoom: {
                RTCPermissions.canNotifyRoom(
                    $0, powerLevels: state?.powerLevels,
                    createSender: state?.createEventSender, createContent: state?.createEventContent)
            },
            now: now)
        guard let invite = invites.filter({ !excluding.contains($0.eventId) })
            .max(by: { $0.expiresAt < $1.expiresAt })
        else { return nil }
        // The caller's own membership says which media they started with.
        let callerIntent = members.lazy
            .filter { $0.key.sender == invite.sender }
            .compactMap { RTCMember(content: $0.event.content) }
            .first { $0.membership == .join && $0.slotId == invite.slotId }?
            .application.flatMap(CallApplication.init)?.intent
        let caller = room.memberDetails[invite.sender]
        return IncomingRing(
            id: invite.eventId, roomId: roomId, callerId: invite.sender,
            callerName: caller?.displayname ?? invite.sender.value,
            callerAvatarURL: caller?.avatarUrl,
            roomName: room.displayName, roomAvatarURL: room.avatarURL?.value,
            isDirect: room.isDirect,
            intent: callerIntent ?? invite.invite.legacyIntent ?? .video,
            expiresAt: invite.expiresAt)
    }

    /// Whether a call can be started or joined in `roomId`, and why not:
    /// server support, the room's `m.call` slot, and the local user's
    /// permissions. Fetches the slot once if an older store never saw it.
    func callAvailability(
        roomId: RoomId, reader: MatrixStoreReader?, roomIsEncrypted: Bool
    ) async -> RTCCallAvailability {
        // Nothing about the room matters without server support; skip the
        // slot lookup, which can cost a request on a room's first check.
        guard await serverSupported(),
              let context = await callSlotContext(roomId: roomId, reader: reader)
        else { return .serverUnsupported }
        return RTCCallAvailability.evaluate(
            serverSupported: context.serverSupported,
            slot: context.slot,
            roomIsEncrypted: roomIsEncrypted,
            canOpenSlot: context.canOpenSlot,
            canJoin: context.canJoin)
    }

    /// Whether calls are on in `roomId`, whether the local user may turn
    /// them on or off, and whether the homeserver supports calls; nil
    /// when signed out.
    func callSetting(roomId: RoomId, reader: MatrixStoreReader?) async -> CallSetting? {
        guard let context = await callSlotContext(roomId: roomId, reader: reader) else { return nil }
        return CallSetting(
            isEnabled: context.slot?.status == .open, canChange: context.canOpenSlot,
            homeserverSupportsCalls: context.serverSupported)
    }

    /// The inputs to a room's call availability: server support, the
    /// `m.call` slot, and the local user's permissions. Nil when signed
    /// out.
    private func callSlotContext(roomId: RoomId, reader: MatrixStoreReader?) async -> (
        serverSupported: Bool, slot: RTCSlot?, canOpenSlot: Bool, canJoin: Bool
    )? {
        guard let userId = client.userId, let slotLoader else { return nil }
        let serverSupported = await serverSupported()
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
        return (
            serverSupported: serverSupported,
            slot: contents[slotId].flatMap { RTCSlot(stateKey: slotId, content: $0) },
            canOpenSlot: check(RTCPermissions.canOpenSlot),
            canJoin: check(RTCPermissions.canJoin))
    }
}
