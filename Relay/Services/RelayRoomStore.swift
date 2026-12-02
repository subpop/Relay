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

/// Owns the active normalized store and coalesces room-index rebuilds.
/// Observable room snapshots are published by `RelayClient`, not retained here.
@MainActor
final class RelayRoomStore {
    private(set) var container: ModelContainer?
    private(set) var writer: MatrixStoreWriter?
    private(set) var reader: MatrixStoreReader?
    private(set) var messageSender: MessageSender?
    private var timelinePayloadReader: TimelinePayloadReader?
    private var roomIndex: RoomIndexBuilder?
    private var rebuildTask: Task<Void, Never>?
    private var rebuildRequested = false
    private var rebuildGeneration = UUID()

    /// Wire the writer into the SDK before the first sync can deliver deltas.
    func open(
        for client: MatrixClient, isCurrent: @escaping @MainActor () -> Bool
    ) async -> Bool {
        guard let userId = client.userId,
              let file = MatrixStore.databaseURL(for: userId),
              let container = try? MatrixStore.makeContainer(at: file)
        else {
            RelayLog.store.error("Normalized store unavailable; running without persistence")
            return false
        }
        let writer = MatrixStoreWriter(modelContainer: container)
        do {
            try await writer.setLocalUser(userId)
        } catch {
            RelayLog.store.warning(
                "Store local-user setup failed: \(error.localizedDescription, privacy: .private)")
        }
        guard isCurrent() else { return false }
        self.container = container
        self.writer = writer
        let reader = MatrixStoreReader(modelContainer: container, localUser: userId)
        self.reader = reader
        timelinePayloadReader = TimelinePayloadReader(reader: reader)
        roomIndex = RoomIndexBuilder(container: container, localUser: userId)
        messageSender = MessageSender(
            messages: client.messages, media: client.media,
            rooms: client.rooms, roomState: client.roomState,
            accountData: client.accountData, roomCrypto: client.roomCrypto,
            writer: writer, reader: reader,
            localUser: userId, ownDeviceId: client.deviceId)
        await client.addDeltaSink(writer)
        guard isCurrent() else { return false }
        client.setMarkerHealer(writer)
        client.setCiphertextStore(writer)
        await client.setRoomStateProvider(
            NormalizedRoomStateProvider(modelContainer: container, writer: writer))
        return isCurrent()
    }

    /// Cancel rebuilds without detaching the store (e.g. remote sign-out).
    func stopRebuild() {
        rebuildGeneration = UUID()
        rebuildTask?.cancel()
        rebuildTask = nil
        rebuildRequested = false
    }

    /// Discard the active store and its cached readers after the SDK detaches.
    func reset(userId: UserId?) {
        stopRebuild()
        if let userId, let file = MatrixStore.databaseURL(for: userId) {
            MatrixStore.removeStoreFiles(file: file)
        }
        roomIndex = nil
        timelinePayloadReader = nil
        messageSender = nil
        container = nil
        writer = nil
        reader = nil
    }

    /// Publish each completed index snapshot. A mid-rebuild request runs
    /// one more pass; an old task cannot publish after reset or logout.
    @discardableResult
    func scheduleRebuild(
        onSnapshot: @escaping @MainActor (
            [RelayRoom], [RelayRoom], [RoomId: Set<RoomId>]
        ) -> Void
    ) -> Task<Void, Never> {
        guard roomIndex != nil else { return Task {} }
        if let rebuildTask {
            rebuildRequested = true
            return rebuildTask
        }
        let generation = rebuildGeneration
        let task = Task {
            repeat {
                rebuildRequested = false
                if let index = roomIndex {
                    let result = await index.rebuild()
                    guard !Task.isCancelled, rebuildGeneration == generation else { break }
                    onSnapshot(result.joined, result.invited, result.spaceChildren)
                }
            } while rebuildRequested && !Task.isCancelled
            if rebuildGeneration == generation { rebuildTask = nil }
        }
        rebuildTask = task
        return task
    }

    func memberMap(roomId: RoomId) async -> [UserId: MemberContent] {
        guard let roomIndex else { return [:] }
        return await roomIndex.memberMap(roomId: roomId.value)
    }

    func memberDetails(roomId: RoomId) async -> [RoomMemberDetails] {
        guard let roomIndex else { return [] }
        return await roomIndex.memberDetails(roomId: roomId.value)
    }

    func timelinePayload(roomId: RoomId, limit: Int) async -> TimelinePayload {
        guard let timelinePayloadReader else { return .empty }
        return await timelinePayloadReader.timelinePayload(roomId: roomId, limit: limit)
    }

    func timelinePayloadAround(
        roomId: RoomId, anchorEventId: String, olderLimit: Int, newerLimit: Int
    ) async -> TimelinePayload? {
        guard let timelinePayloadReader else { return nil }
        return await timelinePayloadReader.timelinePayloadAround(
            roomId: roomId, anchorEventId: anchorEventId,
            olderLimit: olderLimit, newerLimit: newerLimit)
    }

    func markerSummary(roomId: RoomId) async -> (
        firstUnreadEventId: String?, prevBatch: String?, historyGapEventId: String?
    ) {
        guard let timelinePayloadReader else { return (nil, nil, nil) }
        return await timelinePayloadReader.markerSummary(roomId: roomId)
    }
}
