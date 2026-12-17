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
import Testing

@testable import Relay

struct RevealedMediaStoreTests {
    private func defaults() throws -> UserDefaults {
        let name = "RevealedMediaStoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func revealPersistsAcrossInstances() throws {
        let defaults = try defaults()
        RevealedMediaStore(defaults: defaults).reveal("mxc://x/a")
        let reloaded = RevealedMediaStore(defaults: defaults)
        #expect(reloaded.isRevealed("mxc://x/a"))
        #expect(!reloaded.isRevealed("mxc://x/b"))
    }

    @Test func oldestRevealsDropPastCapacity() throws {
        let defaults = try defaults()
        let store = RevealedMediaStore(defaults: defaults, capacity: 2)
        store.reveal("mxc://x/a")
        store.reveal("mxc://x/b")
        store.reveal("mxc://x/a")
        store.reveal("mxc://x/c")
        #expect(!store.isRevealed("mxc://x/a"))
        #expect(store.isRevealed("mxc://x/b"))
        #expect(store.isRevealed("mxc://x/c"))
        #expect(!RevealedMediaStore(defaults: defaults, capacity: 2).isRevealed("mxc://x/a"))
    }
}
