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

import AVFoundation
import Foundation
import MatrixKit
import os
import RelayShared
import UserNotifications

/// An incoming call as a system notification, used while Relay isn't the
/// active app. macOS applies the user's Focus to it: if the Focus allows
/// Relay it rings, otherwise it waits quietly in Notification Center.
/// Apps can't read whether a Focus allows them without a capability
/// personal teams can't sign, so the notification is how ringing follows
/// the Focus.
enum CallRingNotification {
    nonisolated static let categoryIdentifier = "INCOMING_CALL"
    nonisolated static let acceptVideoActionIdentifier = "ACCEPT_CALL_VIDEO"
    nonisolated static let acceptAudioActionIdentifier = "ACCEPT_CALL_AUDIO"
    nonisolated static let declineActionIdentifier = "DECLINE_CALL"
    /// `userInfo` keys.
    nonisolated static let roomIdKey = "roomId"
    nonisolated static let inviteIdKey = "inviteId"

    /// The notification category, with its Accept and Decline actions.
    static var category: UNNotificationCategory {
        UNNotificationCategory(
            identifier: categoryIdentifier,
            actions: [
                UNNotificationAction(
                    identifier: acceptVideoActionIdentifier,
                    title: String(localized: "Accept with Video", comment: "Incoming call notification action"),
                    options: [.foreground]),
                UNNotificationAction(
                    identifier: acceptAudioActionIdentifier,
                    title: String(localized: "Accept with Audio Only", comment: "Incoming call notification action"),
                    options: [.foreground]),
                UNNotificationAction(
                    identifier: declineActionIdentifier,
                    title: String(localized: "Decline", comment: "Incoming call notification action: decline the call"),
                    options: [.destructive]),
            ],
            intentIdentifiers: [])
    }

    static func post(_ ring: IncomingRing) async {
        let content = UNMutableNotificationContent()
        content.title = ring.title
        content.body = ring.subtitle
        content.sound = ringtone()
        content.categoryIdentifier = categoryIdentifier
        content.threadIdentifier = ring.roomId.value
        content.userInfo = [roomIdKey: ring.roomId.value, inviteIdKey: ring.id.value]
        do {
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: identifier(for: ring.id), content: content, trigger: nil))
        } catch {
            RelayLog.calls.error("Ring notification failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Take the ring's notification down once it stops ringing.
    static func remove(_ inviteId: EventId) {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [identifier(for: inviteId)])
        center.removePendingNotificationRequests(withIdentifiers: [identifier(for: inviteId)])
    }

    private static func identifier(for inviteId: EventId) -> String { "ring-\(inviteId.value)" }

    // MARK: - Ringtone

    private static let ringtoneName = "RelayRing.caf"
    /// Custom notification sounds must be shorter than 30 seconds.
    private static let ringtoneLength: Double = 25
    /// Two rings, then a pause, like `Ringtone`.
    private static let ringOffsets: [Double] = [0, 0.45]
    private static let ringPeriod: Double = 2.5

    /// The ring pattern as a notification sound, built on first use from
    /// the system Glass sound (system sounds can't ship in the bundle). It
    /// goes in the app group's `Library/Sounds`, where notification sounds
    /// are also looked up: the app container's `Library/Sounds` links to
    /// the user's, which the sandbox can't write. The default sound if
    /// that fails.
    private static func ringtone() -> UNNotificationSound {
        guard let file = AppGroup.containerURL?.appending(path: "Library/Sounds/\(ringtoneName)") else {
            return .default
        }
        if !FileManager.default.fileExists(atPath: file.path) {
            do {
                try writeRingtone(to: file)
            } catch {
                RelayLog.calls.error("Ringtone not built: \(error.localizedDescription, privacy: .public)")
                return .default
            }
        }
        return UNNotificationSound(named: UNNotificationSoundName(ringtoneName))
    }

    private static func writeRingtone(to file: URL) throws {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let source = try AVAudioFile(forReading: URL(filePath: "/System/Library/Sounds/Glass.aiff"))
        let format = source.processingFormat
        guard
            let ring = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(source.length)),
            let pattern = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(ringtoneLength * format.sampleRate))
        else { throw CocoaError(.fileWriteUnknown) }
        try source.read(into: ring)
        guard let ringSamples = ring.floatChannelData, let patternSamples = pattern.floatChannelData else {
            throw CocoaError(.fileWriteUnknown)
        }
        pattern.frameLength = pattern.frameCapacity
        let total = Int(pattern.frameLength)
        for channel in 0..<Int(format.channelCount) {
            patternSamples[channel].initialize(repeating: 0, count: total)
        }
        var cycleStart = 0.0
        while cycleStart < ringtoneLength {
            for offset in ringOffsets {
                let start = Int((cycleStart + offset) * format.sampleRate)
                let count = min(Int(ring.frameLength), total - start)
                guard count > 0 else { continue }
                for channel in 0..<Int(format.channelCount) {
                    (patternSamples[channel] + start).update(from: ringSamples[channel], count: count)
                }
            }
            cycleStart += ringPeriod
        }
        // 16-bit linear PCM, a format notification sounds accept.
        let output = try AVAudioFile(forWriting: file, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        try output.write(from: pattern)
    }
}
