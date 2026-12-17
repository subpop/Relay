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

import CoreMedia
import Foundation
import LiveKit
import os
import ScreenCaptureKit
import Synchronization

/// Screen capture on Instruments' os_signpost track, beside the call's.
private nonisolated let screenShareSignposter = OSSignposter(
    subsystem: "app.subpop.Relay.performance", category: "Calls")

/// Shares a display, window or app into a call.
///
/// Presents the system content-sharing picker (the one FaceTime uses),
/// captures the choice with our own `SCStream`, and feeds its frames to a
/// LiveKit screen-share track. Choosing in the picker is the user's
/// consent, so no Screen Recording permission is needed, and macOS
/// provides the menu-bar sharing controls and Presenter Overlay.
///
/// LiveKit's own `MacOSScreenCapturer` can't capture a picker selection
/// (it builds its filter from `SCDisplay`/`SCWindow` objects), hence the
/// stream here. App audio goes to LiveKit's audio mixer, as in LiveKit's
/// capturer. The controller never touches the room: its owner publishes
/// the track ``start()`` returns.
@MainActor
final class ScreenShareController: NSObject {
    enum Event: Sendable, Equatable {
        /// The share ended outside Relay: Stop Sharing in the menu bar, or
        /// capture failing.
        case stopped
        /// Presenter Overlay turned on or off. While on, the shared frames
        /// include the presenter's camera. macOS doesn't say whether it's
        /// the small or large overlay.
        case presenterOverlay(isOn: Bool)
    }

    /// Changes the owner acts on, until the share stops.
    let events: AsyncStream<Event>
    private let eventContinuation: AsyncStream<Event>.Continuation

    private let sink = ScreenFrameSink()
    private var stream: SCStream?
    /// The picker selection ``start()`` is waiting for.
    private var selection: CheckedContinuation<SCContentFilter, any Error>?
    private var idleResendTask: Task<Void, Never>?

    /// Frames per second captured and sent.
    nonisolated static let frameRate = 30
    /// The longest edge sent, in pixels: Retina displays are captured
    /// below native resolution to keep the encode manageable.
    nonisolated static let maxLongEdge: CGFloat = 2560

    override init() {
        (events, eventContinuation) = AsyncStream.makeStream()
        super.init()
    }

    /// Presents the picker and starts capturing the user's choice,
    /// returning the screen-share track once its first frame is captured
    /// (LiveKit needs the dimensions to publish). Throws
    /// `CancellationError` if the user closes the picker without choosing.
    func start() async throws -> LocalVideoTrack {
        let filter = try await pickContent()
        let signpost = screenShareSignposter.beginInterval(
            "Start Screen Capture", id: screenShareSignposter.makeSignpostID())
        defer { screenShareSignposter.endInterval("Start Screen Capture", signpost) }
        let size = Self.captureSize(
            contentRect: filter.contentRect, scale: CGFloat(filter.pointPixelScale))
        let track: LocalVideoTrack
        do {
            track = try await makeTrack()
        } catch {
            await stop()
            throw error
        }

        let stream = SCStream(filter: filter, configuration: Self.configuration(size: size), delegate: self)
        self.stream = stream
        do {
            try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.videoQueue)
            try stream.addStreamOutput(sink, type: .audio, sampleHandlerQueue: sink.audioQueue)
            try await stream.startCapture()
            try await waitForFirstFrame()
        } catch {
            await stop()
            throw error
        }
        startIdleResend()
        RelayLog.calls.info(
            "Screen capture started \(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public)")
        return track
    }

    /// A new track fed by the running capture, for publishing again after
    /// the call reconnects (unpublishing stops a track for good).
    func makeTrack() async throws -> LocalVideoTrack {
        let track = await LocalVideoTrack.createBufferTrack(
            source: .screenShareVideo,
            options: BufferCaptureOptions(fps: Self.frameRate))
        guard let capturer = track.capturer as? BufferCapturer else {
            throw ScreenShareError.captureFailed
        }
        sink.attach(capturer)
        return track
    }

    /// Stops capturing. Safe to call more than once.
    func stop() async {
        idleResendTask?.cancel()
        idleResendTask = nil
        selection?.resume(throwing: CancellationError())
        selection = nil
        sink.detach()
        if let stream {
            self.stream = nil
            try? await stream.stopCapture()
        }
        deactivatePicker()
        eventContinuation.finish()
    }

    /// The pixel size to capture `contentRect` (points) at: native pixels,
    /// scaled down so the long edge is at most `maxLongEdge`, rounded to
    /// even numbers for the encoder.
    nonisolated static func captureSize(
        contentRect: CGRect, scale: CGFloat, maxLongEdge: CGFloat = maxLongEdge
    ) -> CGSize {
        let width = contentRect.width * scale
        let height = contentRect.height * scale
        let longEdge = max(width, height)
        let factor = longEdge > maxLongEdge ? maxLongEdge / longEdge : 1
        func even(_ value: CGFloat) -> CGFloat { max(2, (value * factor / 2).rounded() * 2) }
        return CGSize(width: even(width), height: even(height))
    }

    // MARK: - Picker

    private func pickContent() async throws -> SCContentFilter {
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleDisplay, .singleWindow, .singleApplication]
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true
        return try await withCheckedThrowingContinuation { continuation in
            selection = continuation
            picker.present()
        }
    }

    private func deactivatePicker() {
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        // Relay has one share at a time, so nothing else needs the picker.
        picker.isActive = false
    }

    private func pickerChose(_ filter: sending SCContentFilter) {
        if let selection {
            self.selection = nil
            selection.resume(returning: filter)
        } else if let stream {
            // The user changed what's shared from the menu bar: keep the
            // stream and track, retarget them.
            let size = Self.captureSize(
                contentRect: filter.contentRect, scale: CGFloat(filter.pointPixelScale))
            Task {
                do {
                    try await stream.updateContentFilter(filter)
                    try await stream.updateConfiguration(Self.configuration(size: size))
                } catch {
                    RelayLog.calls.error(
                        "Changing shared content failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    private func pickerCancelled() {
        // Cancelling a change from the menu bar keeps the current share.
        selection?.resume(throwing: CancellationError())
        selection = nil
    }

    private func pickerFailed(_ error: any Error) {
        selection?.resume(throwing: error)
        selection = nil
    }

    // MARK: - Capture

    private static func configuration(size: CGSize) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(frameRate))
        configuration.queueDepth = 5
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.showsCursor = true
        configuration.capturesAudio = true
        // The call's own audio would echo back to everyone in it.
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        return configuration
    }

    /// Waits for the first complete frame, failing after a few seconds.
    private func waitForFirstFrame() async throws {
        let sink = sink
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            sink.failFirstFrame(ScreenShareError.noFrames)
        }
        defer { timeout.cancel() }
        try await sink.firstFrame()
    }

    /// ScreenCaptureKit sends no frames while nothing on screen changes;
    /// resend the last one so receivers don't see the share stall.
    private func startIdleResend() {
        let sink = sink
        idleResendTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                sink.resendIfIdle(after: .seconds(1))
            }
        }
    }

    private func captureStopped(_ error: any Error) {
        guard stream != nil else { return }
        RelayLog.calls.info("Screen capture stopped: \(error.localizedDescription, privacy: .public)")
        stream = nil
        eventContinuation.yield(.stopped)
        Task { await stop() }
    }
}

// MARK: - SCContentSharingPickerObserver

// ScreenCaptureKit calls the picker observer and stream delegate on its own
// queues despite the protocols' main-actor annotations; isolated witnesses
// would trip an executor check, so these are nonisolated and hop over.
extension ScreenShareController: SCContentSharingPickerObserver {
    nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?
    ) {
        // Handed straight to the main actor and used only there.
        nonisolated(unsafe) let filter = filter
        Task { @MainActor in self.pickerChose(filter) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in self.pickerCancelled() }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        Task { @MainActor in self.pickerFailed(error) }
    }
}

// MARK: - SCStreamDelegate

extension ScreenShareController: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in self.captureStopped(error) }
    }

    nonisolated func outputVideoEffectDidStart(for stream: SCStream) {
        Task { @MainActor in self.eventContinuation.yield(.presenterOverlay(isOn: true)) }
    }

    nonisolated func outputVideoEffectDidStop(for stream: SCStream) {
        Task { @MainActor in self.eventContinuation.yield(.presenterOverlay(isOn: false)) }
    }
}

nonisolated enum ScreenShareError: LocalizedError {
    case captureFailed
    case noFrames

    var errorDescription: String? {
        switch self {
        case .captureFailed:
            String(localized: "Screen sharing couldn't start.", comment: "Call error")
        case .noFrames:
            String(localized: "The shared screen didn't send any picture.", comment: "Call error")
        }
    }
}

/// Receives captured samples on ScreenCaptureKit's queues: frames go to the
/// LiveKit capturer, app audio to LiveKit's mixer.
nonisolated private final class ScreenFrameSink: NSObject, SCStreamOutput, Sendable {
    let videoQueue = DispatchQueue(label: "app.subpop.Relay.screen-share.video")
    let audioQueue = DispatchQueue(label: "app.subpop.Relay.screen-share.audio")

    private struct State {
        var capturer: BufferCapturer?
        /// The last complete frame, resent while the screen is idle.
        var lastFrame: Frame?
        var lastFrameAt: ContinuousClock.Instant?
        var hasFrame = false
        var firstFrame: CheckedContinuation<Void, any Error>?
    }

    /// A captured pixel buffer. They're immutable once captured, so one
    /// can be shared with the idle resend.
    private struct Frame: @unchecked Sendable {
        let buffer: CVPixelBuffer
    }

    private let state = Mutex(State())

    /// Sends frames to `capturer` from now on, starting with the last one
    /// so a replacement track has its dimensions straight away.
    func attach(_ capturer: BufferCapturer) {
        let lastFrame = state.withLock { state in
            state.capturer = capturer
            return state.lastFrame
        }
        if let lastFrame { capturer.capture(lastFrame.buffer) }
    }

    func detach() {
        let pending = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            let pending = state.firstFrame
            state = State()
            return pending
        }
        pending?.resume(throwing: CancellationError())
    }

    /// Returns once the first complete frame has been captured.
    func firstFrame() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let hasFrame = state.withLock { state in
                if !state.hasFrame { state.firstFrame = continuation }
                return state.hasFrame
            }
            if hasFrame { continuation.resume() }
        }
    }

    func failFirstFrame(_ error: any Error) {
        let pending = state.withLock { state in
            let pending = state.firstFrame
            state.firstFrame = nil
            return pending
        }
        pending?.resume(throwing: error)
    }

    func resendIfIdle(after interval: Duration) {
        let resend = state.withLock { state -> (BufferCapturer, Frame)? in
            guard let capturer = state.capturer, let frame = state.lastFrame,
                  let lastFrameAt = state.lastFrameAt, lastFrameAt.duration(to: .now) >= interval
            else { return nil }
            state.lastFrameAt = .now
            return (capturer, frame)
        }
        if let (capturer, frame) = resend {
            screenShareSignposter.emitEvent("Idle Frame Resend")
            capturer.capture(frame.buffer)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            capture(sampleBuffer)
        case .audio:
            guard let buffer = sampleBuffer.toAVAudioPCMBuffer() else { return }
            AudioManager.shared.mixer.capture(appAudio: buffer)
        default:
            // The participant's microphone is already the call's audio track.
            break
        }
    }

    /// Captures a complete frame; idle and blank frames carry no picture.
    private func capture(_ sampleBuffer: CMSampleBuffer) {
        guard let attachments = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
              let rawStatus = attachments[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let frame = sampleBuffer.imageBuffer
        else { return }
        let stored = Frame(buffer: frame)
        let (capturer, firstFrame) = state.withLock { state in
            state.lastFrame = stored
            state.lastFrameAt = .now
            state.hasFrame = true
            let firstFrame = state.firstFrame
            state.firstFrame = nil
            return (state.capturer, firstFrame)
        }
        // Timestamped on capture, like the idle resends, so they share a clock.
        capturer?.capture(stored.buffer)
        firstFrame?.resume()
    }
}
