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
import AVFoundation
import MatrixKit
import MatrixRTC
import Observation
import os
import SwiftUI

/// Rings for ``RelayClient/incomingRing``: in a floating ringing window
/// with a looping ringtone while Relay is the active app, otherwise as a
/// system notification so macOS applies the user's Focus
/// (``CallRingNotification``). Switching to Relay while a notification
/// rings, e.g. by clicking it, moves the ring into the window.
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
    /// The ring is showing as a notification rather than the window.
    private var isRingingInNotification = false
    private let ringtone = Ringtone()

    init(client: RelayClient, callManager: CallManager, appActions: AppActions) {
        self.client = client
        self.callManager = callManager
        self.appActions = appActions
    }

    /// Follows the ringing invite until the surrounding task is cancelled.
    func run() async {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let activation = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: NSApplication.didBecomeActiveNotification)
            {
                self?.moveRingIntoWindow()
            }
        }
        await withTaskCancellationHandler {
            observe(continuation)
            for await _ in stream {
                observe(continuation)
            }
        } onCancel: {
            continuation.finish()
        }
        activation.cancel()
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
        if NSApp.isActive {
            RelayLog.calls.info("Ringing in the ringing window room=\(ring.roomId.value, privacy: .private(mask: .hash))")
            ringInWindow(ring)
        } else {
            RelayLog.calls.info("Ringing through a notification room=\(ring.roomId.value, privacy: .private(mask: .hash))")
            isRingingInNotification = true
            Task { await CallRingNotification.post(ring) }
        }
    }

    /// Show the ringing window, with the ringtone unless `isSilenced`.
    private func ringInWindow(_ ring: IncomingRing, isSilenced: Bool = false) {
        show(ring, isSilenced: isSilenced)
        if !isSilenced { ringtone.start() }
        AccessibilityNotification.Announcement(String(
            localized: "\(ring.title) is calling",
            comment: "VoiceOver announcement when a call rings; the placeholder is the caller or room"))
            .post()
    }

    /// Relay became active while a notification rings: show the call in
    /// the window, without the ringtone. Relay can't tell whether a Focus
    /// silenced the notification, so only macOS decides whether it rings.
    private func moveRingIntoWindow() {
        guard isRingingInNotification, let ring = client.incomingRing, ring.id == shownRingId,
              !callManager.hasActiveCall
        else { return }
        RelayLog.calls.info("Ring moved into the ringing window room=\(ring.roomId.value, privacy: .private(mask: .hash))")
        isRingingInNotification = false
        CallRingNotification.remove(ring.id)
        ringInWindow(ring, isSilenced: true)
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
        if let shownRingId { CallRingNotification.remove(shownRingId) }
        shownRingId = nil
        isRingingInNotification = false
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

/// Loops the bundled ringtone (``CallRingNotification/ringtoneFileName``)
/// until stopped. The file is a whole number of ring cycles, so it loops
/// without a seam.
@MainActor
final class Ringtone {
    private var player: AVAudioPlayer?

    func start() {
        guard player == nil else { return }
        guard let url = Bundle.main.url(
            forResource: CallRingNotification.ringtoneFileName, withExtension: nil)
        else {
            RelayLog.calls.error("Ringtone missing from the bundle")
            return
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.numberOfLoops = -1
            player.prepareToPlay()
            player.play()
            self.player = player
        } catch {
            RelayLog.calls.error("Ringtone failed to play: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        player?.stop()
        player = nil
    }
}
