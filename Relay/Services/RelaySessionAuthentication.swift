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
import MatrixKit
import MatrixKitCrypto
import OSLog

/// Creates SDK sessions; the facade owns their lifecycle and observable state.
@MainActor
final class RelaySessionAuthentication {
    private let keychain: any KeyStore
    private let transportConfiguration: MatrixTransport.Configuration

    init(
        keychain: any KeyStore,
        transportConfiguration: MatrixTransport.Configuration = .init()
    ) {
        self.keychain = keychain
        self.transportConfiguration = transportConfiguration
    }

    func restore(data: Data?) async -> (client: MatrixClient, userId: String)? {
        guard let data else {
            RelayLog.session.info("No saved session in keychain")
            return nil
        }
        guard
            let stored = try? JSONDecoder().decode(
                RelaySessionPersistence.StoredSession.self, from: data),
            let homeserver = URL(string: stored.homeserver)
        else {
            RelayLog.session.error("Saved session present but undecodable; staying logged out")
            return nil
        }
        RelayLog.session.debug(
            "Session loaded refreshToken=\(RelaySessionPersistence.fingerprint(of: stored.refreshToken), privacy: .public)")
        let client = await MatrixClient.restore(
            homeserver: homeserver,
            userId: UserId(unchecked: stored.userId),
            deviceId: DeviceId(stored.deviceId),
            accessToken: stored.accessToken,
            refreshToken: stored.refreshToken,
            oidcClientId: stored.oidcClientId,
            oidcTokenEndpoint: stored.oidcTokenEndpoint,
            expiresAt: stored.expiresAt,
            keystore: keychain,
            transportConfiguration: transportConfiguration)
        return (client, stored.userId)
    }

    func login(username: String, password: String, homeserver: String) async throws -> MatrixClient {
        try await MatrixClient.login(
            homeserver: Self.homeserverURL(homeserver),
            user: username,
            password: password,
            deviceDisplayName: "Relay (macOS)",
            keystore: keychain,
            transportConfiguration: transportConfiguration)
    }

    func oauthLogin(
        homeserver: String,
        openURL: @escaping @Sendable (URL) async throws -> URL
    ) async throws -> MatrixClient {
        let pending = try await MatrixClient.prepareOIDCBrowserLogin(
            homeserver: Self.homeserverURL(homeserver), clientName: "Relay",
            clientURI: "https://subpop.github.io/Relay",
            logoURI: "https://subpop.github.io/Relay/logo-256.png",
            redirectURI: "io.github.subpop.relay:/",
            transportConfiguration: transportConfiguration)
        let callback: URL
        do {
            callback = try await openURL(pending.authorizationURL)
        } catch {
            // Cancelled or failed in the browser: release the pending login's transport.
            await MatrixClient.cancelOIDCBrowserLogin(pending)
            throw error
        }
        guard
            let components = URLComponents(url: callback, resolvingAgainstBaseURL: false),
            let code = components.queryItems?.first(where: { $0.name == "code" })?.value,
            let state = components.queryItems?.first(where: { $0.name == "state" })?.value
        else {
            await MatrixClient.cancelOIDCBrowserLogin(pending)
            throw RelayError.oauthInvalidURL
        }
        return try await MatrixClient.completeOIDCBrowserLogin(
            pending, code: code, state: state, keystore: keychain)
    }

    static func homeserverURL(_ homeserver: String) throws -> URL {
        let trimmed = homeserver.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixed = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: prefixed) else {
            throw RelayError.oauthInvalidURL
        }
        return url
    }
}
