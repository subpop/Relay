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

/// When a call should give up on LiveKit's own reconnect and rejoin with
/// a fresh membership, and how rejoins back off.
///
/// Definite failures (our membership lost, LiveKit disconnecting on its
/// own) rejoin at once. A reconnect that merely takes long only counts
/// as stuck once the network is demonstrably back, and the patience is
/// measured in round trips, so a slow link waits longer than a fast one.
enum CallReconnectPolicy {
    /// Never give up on a reconnect sooner than this.
    static let minimumPatience: Duration = .seconds(15)
    /// About how many sequential round trips a full rejoin takes; a
    /// reconnect still running after this many has likely stalled.
    static let rejoinRoundTrips = 12
    /// Rejoin attempts before the call is reported as disconnected.
    static let maxRejoinAttempts = 5
    /// The longest wait between rejoin attempts.
    static let maxBackoff: Duration = .seconds(30)

    /// How long LiveKit may stay reconnecting before we rejoin ourselves.
    static func reconnectPatience(requestTimeout: Duration) -> Duration {
        max(minimumPatience, requestTimeout * rejoinRoundTrips)
    }

    /// Whether a reconnect that has run for `reconnectingFor` is stuck:
    /// past its patience, with the Mac online and the homeserver having
    /// answered since the reconnect began (so the network is back and
    /// LiveKit still isn't).
    static func isReconnectStuck(
        reconnectingFor: Duration, requestTimeout: Duration,
        isNetworkConnected: Bool, homeserverAnsweredSinceReconnecting: Bool
    ) -> Bool {
        isNetworkConnected && homeserverAnsweredSinceReconnecting
            && reconnectingFor >= reconnectPatience(requestTimeout: requestTimeout)
    }

    /// The wait before rejoin attempt `attempt` (0-based) is retried:
    /// doubling from the request timeout, capped at `maxBackoff`.
    static func backoff(afterAttempt attempt: Int, requestTimeout: Duration) -> Duration {
        min(maxBackoff, requestTimeout * (1 << min(attempt, 10)))
    }
}
