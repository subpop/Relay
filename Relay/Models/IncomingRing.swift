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
import MatrixRTC

/// A call invite ringing the user (MSC4075), with what the ringing window
/// shows about it.
struct IncomingRing: Identifiable, Equatable, Sendable {
    /// The invite's event ID.
    var id: EventId
    var roomId: RoomId
    var callerId: UserId
    var callerName: String
    var callerAvatarURL: String?
    var roomName: String
    var roomAvatarURL: String?
    var isDirect: Bool
    /// The caller's media, which accepting defaults to.
    var intent: CallApplication.Intent
    /// When the invite stops ringing on its own.
    var expiresAt: Date

    /// The caller in a DM, otherwise the room.
    var title: String { isDirect ? callerName : roomName }

    var subtitle: String {
        switch (isDirect, intent) {
        case (true, .video):
            String(localized: "Incoming video call", comment: "Ringing window: a DM video call")
        case (true, .audio):
            String(localized: "Incoming audio call", comment: "Ringing window: a DM audio call")
        case (false, .video):
            String(
                localized: "\(callerName) is calling · Video",
                comment: "Ringing window: a room video call; the placeholder is the caller's name")
        case (false, .audio):
            String(
                localized: "\(callerName) is calling · Audio",
                comment: "Ringing window: a room audio call; the placeholder is the caller's name")
        }
    }

    /// The avatar matching ``title``.
    var avatarURL: String? { isDirect ? callerAvatarURL : roomAvatarURL }
}
