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
struct SessionLifecycleTests {
    @Test func lateRestoreDoesNotOverwriteNewerSessionState() async {
        let keychain = SuspendedSessionKeyStore()
        let client = RelayClient(keychain: keychain)
        let restore = Task { await client.restoreSession() }
        await keychain.waitForLoad()
        await client.logout()

        // A newer sign-in can enter its loading state before the old read finishes.
        client.authState = .loggingIn
        await keychain.finishLoad()
        await restore.value
        #expect(client.authState == .loggingIn)
    }
}

private actor SuspendedSessionKeyStore: KeyStore {
    private var loadStarted = false
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var loadWaiter: CheckedContinuation<Data?, Never>?

    func waitForLoad() async {
        if loadStarted { return }
        await withCheckedContinuation { startedWaiter = $0 }
    }

    func finishLoad() {
        loadWaiter?.resume(returning: nil)
        loadWaiter = nil
    }

    func load(_ key: KeyStoreKey) async throws -> Data? {
        loadStarted = true
        startedWaiter?.resume()
        startedWaiter = nil
        return await withCheckedContinuation { loadWaiter = $0 }
    }

    func save(_ data: Data, for key: KeyStoreKey) async throws {}
    func delete(_ key: KeyStoreKey) async throws {}
}
