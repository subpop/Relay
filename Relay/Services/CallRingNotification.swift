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
import os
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

    /// The bundled ringtone (`Ringtone.caf`, from
    /// `scripts/generate-ringtone.swift`), shared with the ringing window.
    nonisolated static let ringtoneFileName = "Ringtone.caf"

    private static func ringtone() -> UNNotificationSound {
        UNNotificationSound(named: UNNotificationSoundName(ringtoneFileName))
    }
}
