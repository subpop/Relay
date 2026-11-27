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

/// What the room toolbar's Call button does, and why it is disabled when
/// it is: derived from a room's ``RTCCallAvailability``.
struct CallButtonState: Equatable {
    enum Action: Equatable {
        /// Join or start the call.
        case start
        /// Enable calls in the room (open its `m.call` slot) after the
        /// user confirms, then start the call.
        case enableThenStart
        /// Nothing: the button is disabled and `help` says why.
        case unavailable
    }

    var action: Action
    /// Tooltip text, explaining the action or why it is unavailable.
    var help: String

    var isEnabled: Bool { action != .unavailable }

    /// The state for a room's availability; nil while it is being checked.
    init(_ availability: RTCCallAvailability?) {
        switch availability {
        case nil:
            action = .unavailable
            help = String(
                localized: "Checking whether calls are available…",
                comment: "Call button tooltip while call availability is being determined")
        case .available:
            action = .start
            help = String(localized: "Start a call", comment: "Call button tooltip")
        case .slotClosed(canOpen: true), .slotMisconfigured(canFix: true):
            action = .enableThenStart
            help = String(
                localized: "Enable calls in this room and start a call",
                comment: "Call button tooltip when the user can enable calls in the room")
        case .slotClosed(canOpen: false):
            action = .unavailable
            help = String(
                localized: "Calls aren’t enabled in this room. A room admin can enable them.",
                comment: "Call button tooltip when calls are off and the user cannot turn them on")
        case .slotMisconfigured(canFix: false):
            action = .unavailable
            help = String(
                localized: "Calls in this room need updating after its encryption changed. A room admin can update them.",
                comment: "Call button tooltip when the room's call settings no longer match its encryption")
        case .notPermitted:
            action = .unavailable
            help = String(
                localized: "You don’t have permission to join calls in this room.",
                comment: "Call button tooltip when the user's power level is too low to join calls")
        case .serverUnsupported:
            action = .unavailable
            help = String(
                localized: "Your homeserver doesn’t support calls yet.",
                comment: "Call button tooltip when the homeserver lacks stable MatrixRTC support")
        }
    }
}
