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
struct RelaySessionAuthenticationTests {
    @Test func homeserverURLAcceptsBareHostAndExplicitScheme() throws {
        #expect(try RelaySessionAuthentication.homeserverURL(" example.org ").absoluteString
                == "https://example.org")
        #expect(try RelaySessionAuthentication.homeserverURL("http://localhost:8008").absoluteString
                == "http://localhost:8008")
    }

    @Test func missingOrUnreadableSavedSessionDoesNotCreateClient() async {
        let keychain = InMemoryKeyStore()
        let authentication = RelaySessionAuthentication(keychain: keychain)
        #expect(await authentication.restore(data: nil) == nil)
        #expect(await authentication.restore(data: Data("invalid session".utf8)) == nil)
    }
}
