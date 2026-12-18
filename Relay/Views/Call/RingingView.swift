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

import MatrixKit
import MatrixRTC
import SwiftUI

/// The content of the ringing window: who is calling, and buttons to
/// decline or accept with audio or video.
struct RingingView: View {
    let ring: IncomingRing
    let isSilenced: Bool
    let onAccept: (CallApplication.Intent) -> Void
    let onDecline: () -> Void
    let onSilence: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("Relay")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if !isSilenced {
                    Button("Silence Ringtone", systemImage: "bell.slash", action: onSilence)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Silence ringtone")
                }
            }

            AvatarView(
                name: ring.title, mxcURL: ring.avatarURL, size: 72,
                colorID: ring.isDirect ? ring.callerId.value : ring.roomId.value)
                .padding(6)
                .overlay {
                    Circle().stroke(.green.opacity(0.4), lineWidth: 5)
                }
                .accessibilityHidden(true)

            VStack(spacing: 2) {
                Text(ring.title)
                    .font(.title3.bold())
                    .lineLimit(2)
                Text(ring.subtitle)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)

            HStack(spacing: 28) {
                RingingButton(
                    title: String(localized: "Decline", comment: "Ringing window: decline the call"),
                    systemImage: "phone.down.fill", tint: .red, action: onDecline)
                    .keyboardShortcut(.cancelAction)
                RingingButton(
                    title: String(localized: "Audio", comment: "Ringing window: accept with the camera off"),
                    systemImage: "phone.fill", tint: .green) { onAccept(.audio) }
                    .keyboardShortcut(ring.intent == .audio ? .defaultAction : nil)
                RingingButton(
                    title: String(localized: "Video", comment: "Ringing window: accept with the camera on"),
                    systemImage: "video.fill", tint: .green) { onAccept(.video) }
                    .keyboardShortcut(ring.intent == .video ? .defaultAction : nil)
            }
        }
        .padding()
        .frame(width: 300)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(
            "\(ring.title), \(ring.subtitle)",
            comment: "VoiceOver label for the ringing window: who is calling, then the kind of call"))
    }
}

/// A round call button with its label underneath.
private struct RingingButton: View {
    let title: String
    let systemImage: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.title2)
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(tint, in: .circle)
                Text(title)
                    .font(.caption)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

#Preview("Direct video call") {
    RingingView(
        ring: IncomingRing(
            id: EventId(unchecked: "$invite"), roomId: RoomId(unchecked: "!dm:x"),
            callerId: UserId(unchecked: "@alice:x"), callerName: "Alice Smith",
            roomName: "Alice Smith", isDirect: true, intent: .video, expiresAt: .now),
        isSilenced: false, onAccept: { _ in }, onDecline: {}, onSilence: {})
        .environment(RelayClient())
        .padding()
}

#Preview("Room audio call") {
    RingingView(
        ring: IncomingRing(
            id: EventId(unchecked: "$invite"), roomId: RoomId(unchecked: "!team:x"),
            callerId: UserId(unchecked: "@bob:x"), callerName: "Bob Jones",
            roomName: "Design Team", isDirect: false, intent: .audio, expiresAt: .now),
        isSilenced: true, onAccept: { _ in }, onDecline: {}, onSilence: {})
        .environment(RelayClient())
        .padding()
}
