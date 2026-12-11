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

import Testing

@testable import Relay

struct PendingRoomLeavesTests {
    private let roomId = "!room:example.com"

    @Test func requestFailureRestoresRoomUnlessSyncAlreadyConfirmedLeave() {
        var pending = PendingRoomLeaves()
        pending.begin(roomId)
        #expect(pending.contains(roomId))

        pending.requestFailed(roomId)
        #expect(!pending.contains(roomId))

        pending.begin(roomId)
        pending.observeSyncLeft(roomId)
        pending.requestFailed(roomId)
        #expect(pending.contains(roomId))
    }

    @Test func waitsForIndexAfterLeaveDelta() {
        var pending = PendingRoomLeaves()
        pending.begin(roomId)
        pending.observeSyncLeft(roomId)

        pending.reconcile(joinedRoomIds: [roomId])
        #expect(pending.contains(roomId))

        pending.reconcile(joinedRoomIds: [])
        #expect(!pending.contains(roomId))
    }

    @Test func waitsForLeaveDeltaAfterIndexUpdate() {
        var pending = PendingRoomLeaves()
        pending.begin(roomId)

        pending.reconcile(joinedRoomIds: [])
        #expect(pending.contains(roomId))

        pending.observeSyncLeft(roomId)
        pending.reconcile(joinedRoomIds: [])
        #expect(!pending.contains(roomId))
    }

    @Test func rejoiningCancelsPendingLeaveConfirmation() {
        var pending = PendingRoomLeaves()
        pending.begin(roomId)
        pending.observeSyncLeft(roomId)

        pending.cancel(roomId)
        pending.reconcile(joinedRoomIds: [])

        #expect(!pending.contains(roomId))
    }

    @Test func resetClearsPendingLeaves() {
        var pending = PendingRoomLeaves()
        pending.begin(roomId)
        pending.observeSyncLeft(roomId)

        pending.reset()

        #expect(!pending.contains(roomId))
    }
}
