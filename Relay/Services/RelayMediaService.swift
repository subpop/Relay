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

import AppKit
import MatrixKit
import OSLog

/// App-side media caching and presentation for the active Matrix client.
@MainActor
final class RelayMediaService {
    private let avatarCache = NSCache<NSString, NSImage>()
    private var loggedMediaFailures = Set<String>()

    init() {
        avatarCache.countLimit = 500
    }

    func downloadMedia(mxcURL: String, client: MatrixClient?) async -> Data? {
        if let hit = await MediaDiskCache.shared.read(key: mxcURL) {
            return hit
        }
        guard let client, let uri = try? MXCURI(mxcURL) else { return nil }
        do {
            let data = try await client.media.download(uri)
            await MediaDiskCache.shared.write(key: mxcURL, data: data)
            return data
        } catch {
            logMediaFailure("download", mxcURL: mxcURL, error: error)
            return nil
        }
    }

    func downloadDecryptedMedia(file: EncryptedFile, client: MatrixClient?) async -> Data? {
        await decryptedMedia(file, cacheKey: file.url, client: client)
    }

    private func decryptedMedia(
        _ file: EncryptedFile, cacheKey: String, client: MatrixClient?
    ) async -> Data? {
        let key = MediaDiskCache.encryptedKey(cacheKey)
        if let cached = await MediaDiskCache.shared.read(key: key),
            let decrypted = try? MediaClient.decryptFile(cached, file: file) {
            return decrypted
        }
        guard let client, let uri = try? MXCURI(file.url) else { return nil }
        do {
            let raw = try await client.media.download(uri)
            let decrypted = try MediaClient.decryptFile(raw, file: file)
            await MediaDiskCache.shared.write(key: key, data: raw)
            return decrypted
        } catch {
            logMediaFailure("decrypted-download", mxcURL: file.url, error: error)
            return nil
        }
    }

    func mediaBytes(_ download: MediaFileHelper.Download, client: MatrixClient?) async -> Data? {
        if let encrypted = download.encryptedFile {
            return await downloadDecryptedMedia(file: encrypted, client: client)
        }
        return await downloadMedia(mxcURL: download.mxcURL, client: client)
    }

    func mediaThumbnail(
        _ download: MediaFileHelper.Download, width: UInt64, height: UInt64,
        client: MatrixClient?
    ) async -> Data? {
        let cacheKey = "\(download.mxcURL)_thumb_\(width)x\(height)"
        if let encrypted = download.encryptedThumbnail {
            if let decrypted = await decryptedMedia(encrypted, cacheKey: cacheKey, client: client) {
                return decrypted
            }
        } else if let hit = await MediaDiskCache.shared.read(key: cacheKey) {
            return hit
        }
        guard let client else { return nil }
        let thumbMXC = download.thumbnailMXCURL ?? download.mxcURL
        if let uri = try? MXCURI(thumbMXC),
           let data = try? await client.media.thumbnail(
                uri, width: Int(width), height: Int(height)),
           !data.isEmpty, NSImage(data: data) != nil {
            await MediaDiskCache.shared.write(key: cacheKey, data: data)
            return data
        }
        return await mediaBytes(download, client: client)
    }

    func avatarThumbnail(mxcURL: String, size: CGFloat, client: MatrixClient?) async -> NSImage? {
        let key = "\(mxcURL)-\(Int(size))" as NSString
        if let cached = avatarCache.object(forKey: key) {
            return cached
        }
        let px = UInt64(size * 2)
        for probe in Self.thumbnailProbeSizes(px: px) {
            let diskKey = "\(mxcURL)_\(probe)"
            if let data = await MediaDiskCache.shared.read(key: diskKey),
                let image = NSImage(data: data) {
                avatarCache.setObject(image, forKey: key)
                return image
            }
        }
        guard let client, let uri = try? MXCURI(mxcURL) else { return nil }
        let pixels = Int(size * 2)
        let diskKey = "\(mxcURL)_\(px)"
        if let data = try? await client.media.thumbnail(
            uri, width: pixels, height: pixels),
            let image = NSImage(data: data) {
            avatarCache.setObject(image, forKey: key)
            await MediaDiskCache.shared.write(key: diskKey, data: data)
            return image
        }
        guard let data = await downloadMedia(mxcURL: mxcURL, client: client),
              let image = NSImage(data: data) else {
            logMediaFailure(
                "avatar-thumbnail", mxcURL: mxcURL,
                error: MediaFileHelper.MediaFileError.downloadFailed)
            return nil
        }
        avatarCache.setObject(image, forKey: key)
        await MediaDiskCache.shared.write(key: diskKey, data: data)
        return image
    }

    func shareCacheAvatarData(mxcURL: String, size: CGFloat, client: MatrixClient?) async -> Data? {
        let px = UInt64(size * 2)
        for probe in Self.thumbnailProbeSizes(px: px) {
            if let data = await MediaDiskCache.shared.read(key: "\(mxcURL)_\(probe)") {
                return data
            }
        }
        guard let image = await avatarThumbnail(mxcURL: mxcURL, size: size, client: client) else {
            return nil
        }
        return image.tiffRepresentation
    }

    private static func thumbnailProbeSizes(px: UInt64) -> [UInt64] {
        [px]
            + [320, 256, 192, 160, 144, 128, 120, 96, 80, 72, 64, 56, 48, 32]
            .filter { $0 != px }
    }

    private func logMediaFailure(_ operation: String, mxcURL: String, error: Error) {
        let key = "\(operation):\(mxcURL)"
        guard !loggedMediaFailures.contains(key) else { return }
        loggedMediaFailures.insert(key)
        Task {
            RelayLog.media.debug(
                "Media \(operation, privacy: .public) failed for \(mxcURL, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
        }
    }

    // MARK: - Media Previews

    /// Sets the account-wide `media_previews` value and returns the
    /// configuration now stored.
    func setMediaPreviews(
        _ value: MediaPreviewConfig.MediaPreviews, client: MatrixClient?
    ) async throws -> MediaPreviewConfig {
        guard let client else { throw MatrixError.notAuthenticated }
        let type = MediaPreviewConfig.eventType
        // Start from the server's copy so other properties, including
        // values this version doesn't recognise, are kept.
        var content = try await client.accountData.get(type) ?? [:]
        content[MediaPreviewConfig.mediaPreviewsKey] = .string(value.rawValue)
        try await client.accountData.put(type, content: content)
        return MediaPreviewConfig(content: content)
    }

    /// Sets a room's `media_previews` value, or removes it (`nil`) so the
    /// account-wide value applies, and returns the room's configuration.
    func setMediaPreviews(
        _ value: MediaPreviewConfig.MediaPreviews?, roomId: RoomId, client: MatrixClient?
    ) async throws -> MediaPreviewConfig {
        guard let client else { throw MatrixError.notAuthenticated }
        let type = MediaPreviewConfig.eventType
        var content = try await client.accountData.getRoom(roomId, type) ?? [:]
        content[MediaPreviewConfig.mediaPreviewsKey] = value.map { .string($0.rawValue) }
        try await client.accountData.putRoom(roomId, type, content: content)
        return MediaPreviewConfig(content: content)
    }

    /// Moves Relay's local media preview settings into account data once
    /// per account, so other clients and devices follow them. When the
    /// account has no global configuration, Relay's local choice is
    /// uploaded. Local per-room overrides become room configurations
    /// unless the room already has a `media_previews` value. A failed
    /// global step is retried at the next launch; per-room failures are
    /// logged and dropped. Returns the configurations it uploaded.
    func migrateLocalMediaPreviewSettings(
        userId: UserId, client: MatrixClient
    ) async -> (global: MediaPreviewConfig?, rooms: [String: MediaPreviewConfig]) {
        let defaults = UserDefaults.standard
        let doneKey = "mediaPreviewConfigMigrated.\(userId.value)"
        let legacyModeKey = "safety.mediaPreviewMode"
        guard !defaults.bool(forKey: doneKey) else { return (nil, [:]) }
        let type = MediaPreviewConfig.eventType
        let key = MediaPreviewConfig.mediaPreviewsKey
        var global: MediaPreviewConfig?
        do {
            if try await client.accountData.get(type) == nil {
                // "privateOnly" was Relay's default, so an unset value maps
                // to `private` too.
                let local: MediaPreviewConfig.MediaPreviews =
                    defaults.string(forKey: legacyModeKey) == "allRooms" ? .on : .private
                let content: [String: AnyCodable] = [key: .string(local.rawValue)]
                try await client.accountData.put(type, content: content)
                global = MediaPreviewConfig(content: content)
            }
        } catch {
            RelayLog.session.warning(
                "Media preview migration failed: \(error.localizedDescription, privacy: .private)")
            return (nil, [:])
        }
        var rooms: [String: MediaPreviewConfig] = [:]
        for (roomId, show) in RoomBehaviorStore.shared.takeMediaPreviewOverrides() {
            let id = RoomId(unchecked: roomId)
            do {
                var content = try await client.accountData.getRoom(id, type) ?? [:]
                guard content[key] == nil else { continue }
                content[key] = .string(show ? "on" : "off")
                try await client.accountData.putRoom(id, type, content: content)
                rooms[roomId] = MediaPreviewConfig(content: content)
            } catch {
                RelayLog.session.warning(
                    "Media preview migration skipped a room: \(error.localizedDescription, privacy: .private)")
            }
        }
        defaults.removeObject(forKey: legacyModeKey)
        defaults.set(true, forKey: doneKey)
        return (global, rooms)
    }
}
