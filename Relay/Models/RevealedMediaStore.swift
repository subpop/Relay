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
import Observation

/// Media the user chose to reveal while previews were hidden, keyed by
/// `mxc://` URI and persisted in UserDefaults.
///
/// Matrix v1.20 requires clients to remember these choices so revealed
/// media stays visible the next time it's displayed. Only the most recent
/// `capacity` reveals are kept.
@Observable
final class RevealedMediaStore {
    static let shared = RevealedMediaStore()

    private static let storageKey = "revealedMedia"
    private let capacity: Int
    private let defaults: UserDefaults
    /// Revealed URIs, oldest first.
    private var order: [String]
    private var revealed: Set<String>

    init(defaults: UserDefaults = .standard, capacity: Int = 1000) {
        self.defaults = defaults
        self.capacity = capacity
        let stored = defaults.stringArray(forKey: Self.storageKey) ?? []
        order = stored
        revealed = Set(stored)
    }

    func isRevealed(_ mxcURI: String) -> Bool {
        revealed.contains(mxcURI)
    }

    func reveal(_ mxcURI: String) {
        guard revealed.insert(mxcURI).inserted else { return }
        order.append(mxcURI)
        if order.count > capacity {
            let dropped = order.prefix(order.count - capacity)
            revealed.subtract(dropped)
            order.removeFirst(dropped.count)
        }
        defaults.set(order, forKey: Self.storageKey)
    }
}
