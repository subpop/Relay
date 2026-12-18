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
import MatrixRTC

/// The media the user shares when starting or joining a room's call, and
/// how the Call button labels each choice (MSC4196 consent: the user sees
/// whether their camera will be on before joining).
struct CallJoinChoice: Equatable {
    /// The `UserDefaults` key for the media calls start with by default
    /// (Settings › Behavior › Calling).
    nonisolated static let preferredIntentKey = "calling.defaultIntent"

    /// Whether members are already in the call.
    var isOngoing: Bool
    /// Whether every member is in the call audio-only.
    var isAudioOnly: Bool

    /// The choice for a call whose current members disclosed `intents`
    /// (nil where a member did not).
    init(memberIntents intents: [CallApplication.Intent?]) {
        isOngoing = !intents.isEmpty
        isAudioOnly = isOngoing && intents.allSatisfy { $0 == .audio }
    }

    /// The media the Call button's primary action joins with: the user's
    /// `preferred` media, except audio only when every member is
    /// audio-only.
    func defaultIntent(preferring preferred: CallApplication.Intent) -> CallApplication.Intent {
        isAudioOnly ? .audio : preferred
    }

    /// The label for joining with `intent`.
    func title(for intent: CallApplication.Intent) -> String {
        switch (isOngoing, intent) {
        case (true, .video):
            String(localized: "Join with Video", comment: "Call button: join the room's call with the camera on")
        case (true, .audio):
            String(localized: "Join with Audio Only", comment: "Call button: join the room's call with the camera off")
        case (false, .video):
            String(localized: "Start Video Call", comment: "Call button: start a call with the camera on")
        case (false, .audio):
            String(localized: "Start Audio Call", comment: "Call button: start a call with the camera off")
        }
    }

    /// The SF Symbol for joining with `intent`.
    static func systemImage(for intent: CallApplication.Intent) -> String {
        switch intent {
        case .video: "video.fill"
        case .audio: "phone.fill"
        }
    }
}
