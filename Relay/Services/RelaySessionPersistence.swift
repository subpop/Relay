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

import CryptoKit
import MatrixKit
import MatrixKitCrypto
import OSLog

/// Serializes keychain writes and rejects saves from superseded sessions.
@MainActor
final class RelaySessionPersistence {
    struct StoredSession: Codable {
        var homeserver: String
        var userId: String
        var deviceId: String
        var accessToken: String
        var refreshToken: String?
        var oidcClientId: String?
        var oidcTokenEndpoint: String?
        /// Absent from older persisted sessions.
        var expiresAt: Date?
    }

    private static let sessionKey = KeyStoreKey(service: "session", account: "matrix-session")

    private let keychain: any KeyStore
    private(set) var generation = UUID()
    private var lastPersist: Task<Void, any Error>?

    init(keychain: any KeyStore) {
        self.keychain = keychain
    }

    func beginSession() -> UUID {
        generation = UUID()
        return generation
    }

    func load() async throws -> Data? {
        try await keychain.load(Self.sessionKey)
    }

    func delete(generation: UUID? = nil) async throws {
        let previous = lastPersist
        let deletion = Task { @MainActor in
            _ = try? await previous?.value
            guard generation == nil || generation == self.generation else { return }
            try await self.keychain.delete(Self.sessionKey)
        }
        lastPersist = deletion
        try await deletion.value
    }

    /// Each save reads credentials after the previous save completes, so
    /// concurrent rotations cannot leave an older token pair in the keychain.
    func persist(for client: MatrixClient, generation: UUID? = nil) async throws {
        let previous = lastPersist
        let save = Task { @MainActor in
            _ = try? await previous?.value
            try await self.writeSession(for: client, generation: generation)
        }
        lastPersist = save
        try await save.value
    }

    private func writeSession(for client: MatrixClient, generation: UUID?) async throws {
        guard let userId = client.userId?.value,
              let deviceId = client.deviceId?.value
        else {
            throw RelayError.notLoggedIn
        }
        let credentials = await client.session.credentials
        guard let accessToken = credentials.accessToken.nilIfEmpty else {
            throw RelayError.notLoggedIn
        }
        let stored = StoredSession(
            homeserver: client.homeserver.absoluteString,
            userId: userId,
            deviceId: deviceId,
            accessToken: accessToken,
            refreshToken: credentials.refreshToken,
            oidcClientId: credentials.oidcClientId,
            oidcTokenEndpoint: credentials.oidcTokenEndpoint,
            expiresAt: credentials.expiresAt)
        let data = try JSONEncoder().encode(stored)
        if let generation, generation != self.generation {
            throw CancellationError()
        }
        try await keychain.save(data, for: Self.sessionKey)
        RelayLog.session.debug(
            "Session persisted refreshToken=\(Self.fingerprint(of: credentials.refreshToken), privacy: .public)")
    }

    /// A short, non-reversible token tag for diagnostic logs.
    static func fingerprint(of token: String?) -> String {
        guard let token else { return "none" }
        return SHA256.hash(data: Data(token.utf8)).prefix(4)
            .map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
