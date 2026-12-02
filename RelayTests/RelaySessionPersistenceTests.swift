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
import MatrixKitCrypto
import Testing

@testable import Relay

@MainActor
struct RelaySessionPersistenceTests {
    @Test func sessionGenerationChangesOnTransition() {
        let persistence = RelaySessionPersistence(keychain: InMemoryKeyStore())
        let first = persistence.generation
        #expect(persistence.beginSession() != first)
    }

    @Test func storedSessionDecodesWithoutExpiry() throws {
        let data = Data(#"{"homeserver":"https://example.org","userId":"@me:example.org","deviceId":"device","accessToken":"token"}"#.utf8)
        let stored = try JSONDecoder().decode(RelaySessionPersistence.StoredSession.self, from: data)
        #expect(stored.expiresAt == nil)
        #expect(stored.accessToken == "token")
    }

    @Test func usesExistingSessionKey() async throws {
        let keychain = InMemoryKeyStore()
        let key = KeyStoreKey(service: "session", account: "matrix-session")
        try await keychain.save(Data("session".utf8), for: key)
        let persistence = RelaySessionPersistence(keychain: keychain)
        #expect(try await persistence.load() == Data("session".utf8))
        try await persistence.delete()
        #expect(try await keychain.load(key) == nil)
    }

    @Test func staleLogoutCannotDeleteNewSession() async throws {
        let keychain = InMemoryKeyStore()
        let key = KeyStoreKey(service: "session", account: "matrix-session")
        try await keychain.save(Data("new session".utf8), for: key)
        let persistence = RelaySessionPersistence(keychain: keychain)
        let logoutGeneration = persistence.beginSession()
        let newLoginGeneration = persistence.beginSession()

        try await persistence.delete(generation: logoutGeneration)
        #expect(try await keychain.load(key) == Data("new session".utf8))

        try await persistence.delete(generation: newLoginGeneration)
        #expect(try await keychain.load(key) == nil)
    }
}
