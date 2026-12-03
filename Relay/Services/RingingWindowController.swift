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
import MatrixRTC
import Observation
import SwiftUI

/// Shows ``RelayClient/incomingRing`` in a floating ringing window and
/// plays the ringtone while it rings.
///
/// The window is an `NSPanel` rather than a SwiftUI scene so it can float
/// above other apps, including full-screen ones, on every Space, without
/// activating Relay or taking key focus from the app the user is typing in.
@MainActor
final class RingingWindowController {
    private let client: RelayClient
    private let callManager: CallManager
    private let appActions: AppActions
    private var panel: NSPanel?
    private var shownRingId: EventId?
    private let ringtone = Ringtone()

    init(client: RelayClient, callManager: CallManager, appActions: AppActions) {
        self.client = client
        self.callManager = callManager
        self.appActions = appActions
    }

    /// Follows the ringing invite until the surrounding task is cancelled.
    func run() async {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        await withTaskCancellationHandler {
            observe(continuation)
            for await _ in stream {
                observe(continuation)
            }
        } onCancel: {
            continuation.finish()
        }
        close()
    }

    private func observe(_ continuation: AsyncStream<Void>.Continuation) {
        withObservationTracking {
            // Already in a call: don't ring over it.
            update(callManager.hasActiveCall ? nil : client.incomingRing)
        } onChange: {
            continuation.yield()
        }
    }

    private func update(_ ring: IncomingRing?) {
        guard let ring else {
            close()
            return
        }
        guard ring.id != shownRingId else { return }
        shownRingId = ring.id
        show(ring)
        ringtone.start()
        AccessibilityNotification.Announcement(String(
            localized: "\(ring.title) is calling",
            comment: "VoiceOver announcement when a call rings; the placeholder is the caller or room"))
            .post()
    }

    private func show(_ ring: IncomingRing, isSilenced: Bool = false) {
        let content = RingingView(
            ring: ring, isSilenced: isSilenced,
            onAccept: { [weak self] intent in self?.accept(ring, intent: intent) },
            onDecline: { [weak self] in self?.decline(ring) },
            onSilence: { [weak self] in
                self?.ringtone.stop()
                self?.show(ring, isSilenced: true)
            })
            .environment(client)
        let panel = panel ?? makePanel()
        panel.contentView = NSHostingView(rootView: content)
        panel.setContentSize(panel.contentView?.fittingSize ?? .zero)
        position(panel)
        panel.orderFrontRegardless()
        self.panel = panel
    }

    private func makePanel() -> NSPanel {
        let panel = RingingPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        return panel
    }

    /// Top-right of the screen with the menu bar, like notifications.
    private func position(_ panel: NSPanel) {
        guard let screen = NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let margin: CGFloat = 16
        panel.setFrameTopLeftPoint(NSPoint(
            x: visible.maxX - panel.frame.width - margin, y: visible.maxY - margin))
    }

    private func close() {
        ringtone.stop()
        panel?.orderOut(nil)
        shownRingId = nil
    }

    private func accept(_ ring: IncomingRing, intent: CallApplication.Intent) {
        client.dismissRing(ring)
        appActions.acceptedRing = AcceptedRing(roomId: ring.roomId, intent: intent)
        close()
    }

    private func decline(_ ring: IncomingRing) {
        close()
        Task { await client.declineRing(ring) }
    }
}

/// A borderless panel that can still take key status when clicked, so
/// Return and Escape reach its buttons.
private final class RingingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// Loops a ring pattern until stopped: two rings, then a pause.
@MainActor
final class Ringtone {
    private var task: Task<Void, Never>?

    func start() {
        guard task == nil else { return }
        task = Task {
            while !Task.isCancelled {
                for _ in 0..<2 {
                    NSSound(named: "Glass")?.play()
                    try? await Task.sleep(for: .milliseconds(450))
                }
                try? await Task.sleep(for: .seconds(1.6))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}
