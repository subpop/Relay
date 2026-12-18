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

/// What the room toolbar's Call button does, derived from a room's
/// ``RTCCallAvailability``. When calls are unavailable the button stays
/// enabled and explains why, so the reason is reachable by click and
/// keyboard rather than only by hovering.
struct CallButtonState: Equatable {
    enum Action: Equatable {
        /// Join or start the call.
        case start
        /// Enable calls in the room (open its `m.call` slot) after the
        /// user confirms, then start the call.
        case enableThenStart
        /// Show ``explanation``: calls can't be made here.
        case explain
        /// Nothing yet: availability is still being checked.
        case checking
    }

    /// Why calls are unavailable, shown when the button is clicked.
    struct Explanation: Equatable {
        var title: String
        var message: String
    }

    var action: Action
    /// Tooltip text: a short phrase for the action or the reason.
    var help: String
    /// Set when `action` is ``Action/explain``.
    var explanation: Explanation?

    var isEnabled: Bool { action != .checking }

    /// The state for a room's availability; nil while it is being checked.
    /// `serverName` is the user's homeserver, named when it lacks support.
    init(_ availability: RTCCallAvailability?, serverName: String? = nil) {
        explanation = nil
        switch availability {
        case nil:
            action = .checking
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
            action = .explain
            help = String(
                localized: "Calls are off in this room",
                comment: "Call button tooltip when calls are off and the user cannot turn them on")
            explanation = Explanation(
                title: String(
                    localized: "Calls Are Off",
                    comment: "Title of the Call button's explanation when calls are off in the room"),
                message: String(
                    localized: "Calls are turned off in this room. A room admin can turn them on in the room’s Security & Privacy settings.",
                    comment: "Call button explanation when calls are off and the user cannot turn them on"))
        case .slotMisconfigured(canFix: false):
            action = .explain
            help = String(
                localized: "Calls in this room need updating",
                comment: "Call button tooltip when the room's call settings no longer match its encryption")
            explanation = Explanation(
                title: String(
                    localized: "Calls Need Updating",
                    comment: "Title of the Call button's explanation when the room's call settings no longer match its encryption"),
                message: String(
                    localized: "This room’s encryption changed, so its call settings no longer match. A room admin can update them by starting a call.",
                    comment: "Call button explanation when the room's call settings no longer match its encryption"))
        case .notPermitted:
            action = .explain
            help = String(
                localized: "You can’t join calls in this room",
                comment: "Call button tooltip when the user's power level is too low to join calls")
            explanation = Explanation(
                title: String(
                    localized: "You Can’t Join Calls Here",
                    comment: "Title of the Call button's explanation when the user's power level is too low to join calls"),
                message: String(
                    localized: "Your role in this room doesn’t allow joining calls. A room admin can change this in the room’s Permissions settings.",
                    comment: "Call button explanation when the user's power level is too low to join calls"))
        case .serverUnsupported:
            action = .explain
            let title = String(
                localized: "Calls Aren’t Available",
                comment: "Title of the Call button's explanation when the homeserver lacks stable MatrixRTC support")
            if let serverName {
                help = String(
                    localized: "Calls aren’t available on \(serverName)",
                    comment: "Call button tooltip when the homeserver lacks stable MatrixRTC support; the placeholder is the homeserver's name, e.g. matrix.org")
                explanation = Explanation(
                    title: title,
                    message: String(
                        localized: "Your homeserver, \(serverName), doesn’t support calls yet. Calls need MatrixRTC and a LiveKit call server, which your homeserver’s administrator can set up.",
                        comment: "Call button explanation when the homeserver lacks stable MatrixRTC support; the placeholder is the homeserver's name, e.g. matrix.org"))
            } else {
                help = String(
                    localized: "Calls aren’t available on your homeserver",
                    comment: "Call button tooltip when the homeserver lacks stable MatrixRTC support and its name is unknown")
                explanation = Explanation(
                    title: title,
                    message: String(
                        localized: "Your homeserver doesn’t support calls yet. Calls need MatrixRTC and a LiveKit call server, which your homeserver’s administrator can set up.",
                        comment: "Call button explanation when the homeserver lacks stable MatrixRTC support and its name is unknown"))
            }
        }
    }
}
