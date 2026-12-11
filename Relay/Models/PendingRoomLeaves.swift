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

/// Tracks optimistic room removals until sync confirms them and the room
/// index has stopped reporting the room as joined.
struct PendingRoomLeaves: Sendable {
    private(set) var roomIds: Set<String> = []
    private var syncConfirmedRoomIds: Set<String> = []

    func contains(_ roomId: String) -> Bool {
        roomIds.contains(roomId)
    }

    mutating func begin(_ roomId: String) {
        roomIds.insert(roomId)
    }

    mutating func cancel(_ roomId: String) {
        roomIds.remove(roomId)
        syncConfirmedRoomIds.remove(roomId)
    }

    mutating func requestFailed(_ roomId: String) {
        guard !syncConfirmedRoomIds.contains(roomId) else { return }
        roomIds.remove(roomId)
    }

    mutating func observeSyncLeft(_ roomId: String) {
        guard roomIds.contains(roomId) else { return }
        syncConfirmedRoomIds.insert(roomId)
    }

    mutating func reconcile(joinedRoomIds: Set<String>) {
        let completed = syncConfirmedRoomIds.subtracting(joinedRoomIds)
        roomIds.subtract(completed)
        syncConfirmedRoomIds.subtract(completed)
    }

    mutating func reset() {
        roomIds = []
        syncConfirmedRoomIds = []
    }
}
