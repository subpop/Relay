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

/// Per-session verification, recovery, and key-backup workflows.
@MainActor
final class RelayVerificationService {
    enum BackupRestoreKey {
        case backupDisabled
        case unavailable
        case available(Data)
    }

    private let client: MatrixClient
    private var verificationTask: Task<Void, Never>?
    private var secretsTask: Task<Void, Never>?

    init(client: MatrixClient) {
        self.client = client
    }

    /// Restore or create this device's identity, publish device keys, and
    /// configure Olm before the first sync can receive to-device events.
    static func bootstrapEncryption(
        on client: MatrixClient, keystore: (any KeyStore)? = nil
    ) async throws {
        guard let userId = client.userId, let deviceId = client.deviceId
        else {
            throw RelayError.sessionsFailed("Encryption bootstrap: missing session.")
        }
        let store = DeviceIdentityStore(keystore: keystore)
        let identity = DeviceIdentity(
            transport: client.transport, session: client.session)
        if let backup = await store.load(userId: userId, deviceId: deviceId) {
            try await identity.restore(backup)
        } else {
            await identity.generate()
            if let backup = await identity.backup() {
                try await store.save(backup, userId: userId, deviceId: deviceId)
            }
        }
        try await identity.upload()
        if let backup = await identity.backup() {
            let material = try DeviceIdentityKeys.restore(backup)
            try await client.olm.configure(
                identity: material, userId: userId, deviceId: deviceId)
            try await client.olm.ensureKeys()
        }
    }

    func startMonitors(
        onRequest: @escaping @MainActor (RelayClient.IncomingVerification) -> Void,
        onActivity: @escaping @MainActor (String) -> Void,
        onVerificationChanged: @escaping @MainActor () async -> Void
    ) {
        let client = self.client
        if verificationTask == nil {
            verificationTask = Task {
                let stream = await client.verifications.events()
                for await event in stream {
                    guard !Task.isCancelled else { return }
                    switch event {
                    case .requestReceived(let request):
                        RelayLog.session.info(
                            "Verification request received from \(request.sender.value, privacy: .private(mask: .hash)) device \(request.deviceId, privacy: .private(mask: .hash))")
                        onActivity("Verification request received")
                        onRequest(RelayClient.IncomingVerification(
                            flowId: request.transactionId,
                            deviceId: request.deviceId,
                            senderId: request.sender.value))
                    case .sessionFinished:
                        onActivity("Verification completed")
                        await onVerificationChanged()
                    case .sasReady:
                        break
                    case .failed(let transactionId, let message):
                        RelayLog.session.error(
                            "Verification failed \(transactionId, privacy: .private(mask: .hash)): \(message, privacy: .private)")
                        onActivity("Verification failed")
                    }
                }
            }
        }
        if secretsTask == nil {
            secretsTask = Task {
                let stream = await client.secrets.events()
                for await _ in stream {
                    guard !Task.isCancelled else { return }
                    RelayLog.session.info(
                        "Cross-signing secrets received: refreshing verification state")
                    onActivity("Cross-signing secrets received")
                    await onVerificationChanged()
                }
            }
        }
    }

    func stop() {
        verificationTask?.cancel()
        verificationTask = nil
        secretsTask?.cancel()
        secretsTask = nil
    }

    func refreshState() async -> (verified: Bool, checked: Bool) {
        await client.refreshVerificationState()
        return (client.isSessionVerified, client.hasCheckedVerificationState)
    }

    func encryptionStatus() async -> EncryptionStatus {
        await client.encryptionStatus()
    }

    func otherDeviceVerificationCounts() async -> (verified: Int, unverified: Int)? {
        guard let userId = client.userId, let ownDevice = client.deviceId,
              let queried = try? await client.keys.queryKeys(users: [userId]),
              let devices = queried.deviceKeys[userId.value]
        else { return nil }
        var verified = 0
        var unverified = 0
        for (deviceId, device) in devices where deviceId != ownDevice.value {
            if await client.crossSigning.isDeviceVerified(device) {
                verified += 1
            } else {
                unverified += 1
            }
        }
        return (verified, unverified)
    }

    func declineRequest(_ request: RelayClient.IncomingVerification) async {
        try? await client.verifications.declineRequest(Self.sdkRequest(request))
    }

    var monitor: VerificationMonitor { client.verifications }

    func requestVerification(userId: String, deviceId: String?) async throws -> VerificationSession {
        try await client.verifications.requestVerification(
            userId: UserId(unchecked: userId), deviceId: deviceId)
    }

    func acceptRequest(_ request: RelayClient.IncomingVerification) async throws -> VerificationSession {
        try await client.verifications.acceptRequest(Self.sdkRequest(request))
    }

    private static func sdkRequest(
        _ request: RelayClient.IncomingVerification
    ) -> MatrixKit.IncomingVerificationRequest {
        MatrixKit.IncomingVerificationRequest(
            transactionId: request.flowId,
            sender: UserId(unchecked: request.senderId),
            deviceId: request.deviceId)
    }

    func confirm(_ session: VerificationSession) async throws {
        try await client.verifications.confirm(session)
    }

    func completeSelfVerification(
        _ session: VerificationSession
    ) async throws -> RelayClient.SelfVerifyCompletion? {
        guard let userId = client.userId, await session.peerUserId == userId else {
            return nil
        }
        if await client.crossSigning.hasKeys {
            guard let peerDevice = await session.peerDeviceId else { return .verified }
            try await client.crossSigning.signDevice(
                userId: userId, deviceId: DeviceId(peerDevice))
            RelayLog.session.info(
                "Signed peer device \(userId, privacy: .private(mask: .hash)):\(peerDevice, privacy: .private(mask: .hash))")
            return .verified
        }
        let peerDevice = await session.peerDeviceId
        _ = try await client.secrets.requestSecrets(from: userId, deviceId: peerDevice)
        RelayLog.session.info(
            "Requested cross-signing secrets: approve key sharing on \(peerDevice ?? "your other device", privacy: .private(mask: .hash))")
        return .waitingForKeyShare
    }

    func recover(
        withRecoveryKey key: String,
        progress: (@Sendable (KeyFetchProgress) async -> Void)?
    ) async throws -> RecoveryOutcome {
        try await client.recover(withRecoveryKey: key, progress: progress)
    }

    func recover(
        withPassphrase passphrase: String,
        progress: (@Sendable (KeyFetchProgress) async -> Void)?
    ) async throws -> RecoveryOutcome {
        try await client.recover(withPassphrase: passphrase, progress: progress)
    }

    func restoreKeyBackup(
        privateKey: Data,
        progress: (@Sendable (KeyFetchProgress) async -> Void)?
    ) async throws -> Int {
        try await client.restoreKeyBackup(privateKey: privateKey, progress: progress)
    }

    func secretShareEvents() async -> AsyncStream<SecretShareEvent> {
        await client.secrets.events()
    }

    func requestBackupKey(from deviceId: String?) async throws -> String {
        guard let userId = client.userId else { throw RelayError.notLoggedIn }
        return try await client.requestBackupKey(from: userId, deviceId: deviceId)
    }

    func keyBackupStatus() async -> KeyBackupStatus? {
        try? await client.keyBackupStatus()
    }

    func setUpKeyBackup() async throws -> NewKeyBackup {
        try await client.setUpKeyBackup()
    }

    func backUpKeysNow() async throws -> KeyBackupStatus {
        try await client.backUpKeysNow()
    }

    func storedBackupKey() async -> Data? {
        guard let key = await client.secrets.backupKey(),
              let info = try? await client.backup.backupInfo(),
              info.accepts(privateKey: key)
        else { return nil }
        return key
    }

    func backupKeyForRestore() async -> BackupRestoreKey {
        guard await encryptionStatus().backupEnabled else { return .backupDisabled }
        if let key = await storedBackupKey() { return .available(key) }
        guard (try? await requestBackupKey(from: nil)) != nil else {
            return .unavailable
        }
        let stream = await secretShareEvents()
        let key = await withTaskGroup(of: Data?.self) { group in
            group.addTask {
                for await event in stream {
                    if case .backupKeyReceived(let key) = event { return key }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(15))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        return key.map(BackupRestoreKey.available) ?? .unavailable
    }
}
