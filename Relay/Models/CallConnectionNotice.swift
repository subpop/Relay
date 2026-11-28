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

/// A connection problem (or its recovery) shown over a call.
///
/// The homeserver being unreachable is deliberately not a notice: media
/// keeps flowing through LiveKit without it, so a warning would only worry
/// people.
enum CallConnectionNotice: Equatable {
    /// The Mac has no network path.
    case offline
    /// LiveKit lost the media connection and is re-establishing it.
    case reconnecting
    /// Briefly confirms recovery after reconnecting.
    case reconnected

    /// The notice for the current conditions, most serious first, or nil
    /// when the call is healthy.
    static func current(
        isNetworkConnected: Bool, isReconnecting: Bool, recentlyReconnected: Bool
    ) -> CallConnectionNotice? {
        if !isNetworkConnected { return .offline }
        if isReconnecting { return .reconnecting }
        if recentlyReconnected { return .reconnected }
        return nil
    }

    var message: String {
        switch self {
        case .offline:
            String(
                localized: "You’re offline. Relay will reconnect when your network returns.",
                comment: "Banner over a call when the Mac has no network connection")
        case .reconnecting:
            String(
                localized: "Reconnecting to the call…",
                comment: "Banner over a call while the media connection is being re-established")
        case .reconnected:
            String(
                localized: "Reconnected",
                comment: "Banner over a call confirming the media connection came back")
        }
    }

    var systemImage: String {
        switch self {
        case .offline: "wifi.slash"
        case .reconnecting: "arrow.triangle.2.circlepath"
        case .reconnected: "checkmark.circle.fill"
        }
    }

    /// Whether the notice reports a problem (rather than recovery).
    var isWarning: Bool { self != .reconnected }
}
