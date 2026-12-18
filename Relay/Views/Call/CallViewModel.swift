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
import LiveKit
import MatrixKit
import MatrixRTC
import OSLog
import SwiftUI
import Synchronization

/// A concrete ``CallViewModelProtocol`` implementation backed by the LiveKit Swift SDK.
///
/// MatrixRTC (the `m.call` slot membership, SFU tokens, and `m.per_member`
/// keys) is run by the ``RTCCallCoordinator`` passed at init; this object
/// handles media. It publishes on one LiveKit room (our SFU) and, per
/// MSC4195, subscribes to a further room on each SFU another member
/// publishes on, installing the coordinator's keys into every room.
///
/// The inner ``Delegate`` class implements `RoomDelegate` for all rooms and
/// dispatches callbacks onto the main actor via `Task { @MainActor in … }`
/// so that UI state mutations are always performed on the correct actor
/// without requiring LiveKit itself to be `@MainActor`-aware.
/// Call activity for Instruments' os_signpost track, to line energy and
/// CPU use up with what the call was doing: state intervals (call active,
/// camera, screen share, captions, Presenter Overlay), operation intervals
/// (connect, rejoin, publishing), and events on hot paths.
private nonisolated let callSignposter = OSSignposter(
    subsystem: "app.subpop.Relay.performance", category: "Calls")

/// A signpost interval that spans for as long as a state holds.
private struct SignpostSpan {
    private let name: StaticString
    private var state: OSSignpostIntervalState?

    init(_ name: StaticString) {
        self.name = name
    }

    mutating func set(_ isActive: Bool) {
        if isActive, state == nil {
            state = callSignposter.beginInterval(name, id: callSignposter.makeSignpostID())
        } else if !isActive, let state {
            callSignposter.endInterval(name, state)
            self.state = nil
        }
    }
}

@Observable
@MainActor
final class CallViewModel: CallViewModelProtocol {
    private(set) var state: CallState = .idle {
        didSet { callActiveSpan.set(state == .connected) }
    }
    private(set) var participants: [CallParticipant] = []
    private(set) var isLocalCameraEnabled: Bool = false {
        didSet { cameraSpan.set(isLocalCameraEnabled) }
    }
    private(set) var isLocalMicrophoneEnabled: Bool = false
    private(set) var isLocalScreenShareEnabled: Bool = false {
        didSet { screenShareSpan.set(isLocalScreenShareEnabled) }
    }
    private(set) var isPresenterOverlayOn: Bool = false {
        didSet { presenterOverlaySpan.set(isPresenterOverlayOn) }
    }

    // MARK: - Signposts

    @ObservationIgnored private var callActiveSpan = SignpostSpan("Call Active")
    @ObservationIgnored private var cameraSpan = SignpostSpan("Camera On")
    @ObservationIgnored private var screenShareSpan = SignpostSpan("Screen Sharing")
    @ObservationIgnored private var presenterOverlaySpan = SignpostSpan("Presenter Overlay")
    @ObservationIgnored private var captionsSpan = SignpostSpan("Captions On")
    private(set) var localParticipantID: String?
    /// Human-readable label for the current step inside `.connecting`.
    /// Updated as the connect path moves through LiveKit attach, key
    /// install, key distribution, and media start. Cleared when the call
    /// reaches `.connected` or `.failed`.
    private(set) var connectingPhase: String?
    /// Incremented whenever video tracks change, triggering SwiftUI to
    /// re-evaluate `videoContent(for:)` and pick up new or removed tracks.
    private(set) var videoTrackRevision: UInt = 0 {
        // Each bump re-renders the call's video views.
        didSet { callSignposter.emitEvent("Video Track Revision") }
    }

    /// Camera inputs available to the system, for the in-call picker.
    private(set) var availableCameras: [CameraDevice] = []
    /// The `uniqueID` of the camera currently in use, or `nil` before one is
    /// resolved.
    private(set) var selectedCameraID: String?

    /// Microphone inputs available to the system, for the in-call picker.
    private(set) var availableAudioInputs: [AudioInputDevice] = []
    /// The deviceId of the audio input currently in use.
    private(set) var selectedAudioInputID: String?

    @ObservationIgnored
    private let room = LiveKit.Room()
    @ObservationIgnored
    private var delegate: Delegate?

    /// Cached video views keyed by participant ID, to avoid recreating
    /// `SwiftUIVideoView` on every SwiftUI re-render.  Each entry stores
    /// the `ObjectIdentifier` of the `VideoTrack` so the cache is
    /// invalidated when the underlying track actually changes.
    ///
    /// `@ObservationIgnored` is critical: without it, the `@Observable`
    /// macro tracks writes to this cache, and because `makeVideoView` is
    /// called directly from SwiftUI view bodies, any cache mutation during
    /// body evaluation triggers an invalidation which re-runs the body
    /// which re-mutates the cache — leading to a constraint-pass crash:
    /// "more Update Constraints in Window passes than there are views".
    @ObservationIgnored
    private var videoViewCache: [String: (trackObjectID: ObjectIdentifier, view: AnyView)] = [:]

    // MARK: - Screen sharing

    /// Captures the shared screen, from the picker until the share stops.
    @ObservationIgnored
    private var screenShare: ScreenShareController?
    @ObservationIgnored
    private var screenSharePublication: LocalTrackPublication?
    /// Follows the share's menu-bar stop and Presenter Overlay.
    @ObservationIgnored
    private var screenShareEventsTask: Task<Void, Never>?

    // MARK: - Camera selection

    /// Maps `CameraDevice.id` (`AVCaptureDevice.uniqueID`) back to the SDK
    /// device so `selectCamera` can resolve a picked entry.
    @ObservationIgnored
    private var cameraDevicesByID: [String: AVCaptureDevice] = [:]
    /// UserDefaults key for the last-used camera, preferred on the next call.
    @ObservationIgnored
    private let selectedCameraDefaultsKey = "selectedCameraUniqueID"

    /// Maps `AudioInputDevice.id` (deviceId) to the SDK audio device so
    /// `selectAudioInput` can resolve a picked entry. Audio input selection is
    /// process-global via `AudioManager.shared`, not per-call.
    @ObservationIgnored
    private var audioInputsByID: [String: AudioDevice] = [:]
    /// UserDefaults key for the last-used microphone, preferred on the next call.
    @ObservationIgnored
    private let selectedAudioInputDefaultsKey = "selectedAudioInputDeviceID"

    // MARK: - E2EE State
    //
    // All of these are implementation details — no SwiftUI view reads
    // them. Marking them `@ObservationIgnored` keeps their writes out of
    // the observation registrar, which eliminates a class of stray
    // invalidations that otherwise pile up during call startup.

    /// The LiveKit key provider used for per-participant AES-GCM frame encryption.
    @ObservationIgnored
    private var keyProvider: BaseKeyProvider?
    /// Runs the MatrixRTC side of the call: membership, SFU tokens, keys.
    @ObservationIgnored
    private let coordinator: RTCCallCoordinator
    /// Our `m.call` settings, re-sent when the camera toggles (intent).
    @ObservationIgnored
    private var callApplication: CallApplication
    /// The latest members and SFU connections from the coordinator.
    @ObservationIgnored
    private var snapshot: RTCCallSnapshot?
    /// Subscribe-only rooms on other members' SFUs, keyed by SFU URL.
    @ObservationIgnored
    private var subscriptionRooms: [URL: LiveKit.Room] = [:]
    @ObservationIgnored
    private var subscriptionKeyProviders: [URL: BaseKeyProvider] = [:]
    /// Remote keys received so far, by `identity|index`, replayed into the
    /// key providers of rooms joined later. Memory only.
    @ObservationIgnored
    private var remoteKeys: [String: RTCMediaKey] = [:]
    /// Our active media key; media is not published before it is installed.
    @ObservationIgnored
    private var ownKey: RTCMediaKey?
    @ObservationIgnored
    private var eventsTask: Task<Void, Never>?
    /// The in-flight hang-up, so a second `disconnect()` (End Call, then
    /// the window closing) waits for it instead of disconnecting LiveKit
    /// before the leave is sent and the delayed leave cancelled.
    @ObservationIgnored
    private var disconnectTask: Task<Void, Never>?
    /// Leaves the call when the Mac goes to sleep.
    @ObservationIgnored
    private var sleepTask: Task<Void, Never>?
    /// Matrix display name for a member's user ID.
    @ObservationIgnored
    private let displayName: @MainActor (UserId) -> String?
    /// Called once the call has ended, however it ended.
    @ObservationIgnored
    private let onEnd: @MainActor () -> Void
    /// Whether the Mac has a network path. Reads an observable property,
    /// so views showing ``connectionNotice`` update when it changes.
    @ObservationIgnored
    private let isNetworkConnected: @MainActor () -> Bool
    /// The homeserver connection's latency and last response, for
    /// deadlines scaled to the network.
    @ObservationIgnored
    private let networkHealth: @Sendable () async -> NetworkHealth

    // MARK: - Connection Health

    /// LiveKit is re-establishing the publishing room's connection.
    @ObservationIgnored
    private(set) var isReconnecting = false
    /// A reconnect has lasted long enough to show. Most quick reconnects
    /// finish in well under a second; flashing a banner for those is noise.
    private(set) var isReconnectingVisible = false
    @ObservationIgnored
    private var reconnectRevealTask: Task<Void, Never>?
    /// Recovery from a reconnect happened moments ago.
    private(set) var recentlyReconnected = false
    /// Joining again with a fresh membership after losing ours, or after
    /// LiveKit's own reconnect stalled.
    private(set) var isRejoining = false
    @ObservationIgnored
    private var rejoinTask: Task<Void, Never>?
    /// Watches a LiveKit reconnect and rejoins if it stalls.
    @ObservationIgnored
    private var reconnectWatchTask: Task<Void, Never>?
    /// When the current reconnect began, to tell whether the homeserver
    /// has answered since.
    @ObservationIgnored
    private var reconnectingSinceDate: Date?
    @ObservationIgnored
    private var reconnectingSince: ContinuousClock.Instant?
    @ObservationIgnored
    private var reconnectedNoticeTask: Task<Void, Never>?

    /// The connection banner to show, or nil when the call is healthy.
    var connectionNotice: CallConnectionNotice? {
        guard state == .connecting || state == .connected else { return nil }
        return .current(
            isNetworkConnected: isNetworkConnected(), isRejoining: isRejoining,
            isReconnecting: isReconnectingVisible, recentlyReconnected: recentlyReconnected)
    }

    // MARK: - Live Captions

    private(set) var isCaptionsEnabled: Bool = false {
        didSet { captionsSpan.set(isCaptionsEnabled) }
    }
    private(set) var captions: [String: String] = [:]

    /// Active caption transcribers keyed by participant identity. Created
    /// lazily when captions are turned on or a remote audio track is
    /// subscribed; torn down when captions are turned off, the participant
    /// leaves, or the call ends.
    @ObservationIgnored
    private var captionTranscribers: [String: CaptionTranscriber] = [:]
    /// The track sid each active transcriber is attached to, keyed by
    /// participant identity. Lets attach/detach distinguish "same live track"
    /// (a redundant attach) from "a different track for a reused identity"
    /// (a leave→rejoin), so identity reuse is handled correctly regardless of
    /// the order LiveKit delivers subscribe vs. unsubscribe/disconnect events.
    @ObservationIgnored
    private var captionTrackSids: [String: Track.Sid] = [:]

    /// Per-participant rolling caption state. `history` accumulates
    /// finalized utterances joined by spaces; `volatile` holds the
    /// in-progress utterance the speaker is currently saying. The
    /// display string is `history + " " + volatile`. New finals append
    /// to history and clear volatile.
    private struct CaptionState {
        var history: String = ""
        var volatile: String = ""

        var displayText: String {
            switch (history.isEmpty, volatile.isEmpty) {
            case (true, true): return ""
            case (true, false): return volatile
            case (false, true): return history
            case (false, false): return history + " " + volatile
            }
        }
    }
    @ObservationIgnored
    private var captionStates: [String: CaptionState] = [:]

    /// Per-participant idle fade timers. Reset on every caption update;
    /// fires only when no new text has arrived, so long sentences stay on
    /// screen as they're being spoken AND for a reasonable read-time after
    /// the speaker stops.
    @ObservationIgnored
    private var captionFadeTasks: [String: Task<Void, Never>] = [:]

    /// Per-participant volatile-update debounce timers. Volatile partials
    /// from `SpeechTranscriber` arrive every ~50–100 ms while a remote is
    /// speaking, and many of them revise the just-shown text. Coalescing
    /// rapid revisions into a single visual update inside a small window
    /// trades a fraction of a second of latency for far less visible
    /// "jumping" of in-progress text. Final results bypass this and apply
    /// immediately — they're authoritative.
    @ObservationIgnored
    private var captionVolatileDebounceTasks: [String: Task<Void, Never>] = [:]
    /// How long to wait before applying the latest volatile partial.
    /// 180 ms is short enough that the displayed text never feels stale
    /// to the speaker but long enough to absorb the typical rate of
    /// recognizer revisions.
    private static let captionVolatileDebounceDelay: Duration = .milliseconds(180)

    /// Reading-rate target for the idle caption fade. Netflix's English
    /// guideline is 17 characters per second for adult viewers; we round
    /// to 17 and add a small buffer so the last word doesn't disappear
    /// the instant the reader catches up. Used to size the fade delay
    /// adaptively so a long sentence stays on screen long enough to
    /// read while a single short word doesn't linger.
    private static let captionReadCharsPerSecond: Double = 17
    /// Floor for the idle fade — Netflix's minimum subtitle duration is
    /// 5⁄6 of a second (833 ms). Anything shorter is too quick to perceive.
    private static let captionMinHoldSeconds: Double = 5.0 / 6.0
    /// Ceiling for the idle fade — Netflix's maximum subtitle duration is
    /// 7 seconds. Beyond this the user has read the line and the screen
    /// should clear, even if the buffer is unusually long.
    private static let captionMaxHoldSeconds: Double = 7.0
    /// Cap on the history string per participant — beyond this we drop
    /// from the head, keeping only the most recent text. Sized for the
    /// 42-char × 2-line Netflix wrap (84 chars visible) plus a buffer
    /// so a recent-but-just-scrolled-off line is still in memory if a
    /// volatile revision needs it.
    private static let captionHistoryMaxChars: Int = 168

    /// The Matrix room ID for this call, used for signaling and log context.
    @ObservationIgnored
    private let roomID: String
    /// Our Matrix user ID, for diagnostics.
    @ObservationIgnored
    private let localUserId: String

    /// Whether this call uses LiveKit-level E2EE (GCM frame encryption).
    /// Mirrors the Matrix room's encryption state.
    private let isE2eeEnabled: Bool

    /// The `m.call` settings a call starts with: the chosen intent (the
    /// camera starts on only for video) and the ability to render both
    /// media kinds.
    static func initialApplication(intent: CallApplication.Intent) -> CallApplication {
        CallApplication(
            intent: intent,
            capabilities: [CallApplication.Capability.renderAudio, CallApplication.Capability.renderVideo])
    }

    /// Creates a call view model; ``connect()`` joins the call.
    ///
    /// - Parameters:
    ///   - coordinator: Runs MatrixRTC for the call (not yet joined).
    ///   - application: The `m.call` settings the coordinator joins with;
    ///     its intent decides whether the camera starts on.
    ///   - roomId: The Matrix room ID string.
    ///   - isRoomEncrypted: Whether the Matrix room is encrypted, which turns
    ///     on LiveKit frame encryption with keys from the coordinator.
    ///   - localUserId: Our Matrix user ID, for diagnostics.
    ///   - displayName: Matrix display name lookup for call members.
    ///   - onEnd: Called once the call ends.
    ///   - isNetworkConnected: Whether the Mac has a network path.
    ///   - networkHealth: The homeserver connection's latency estimate.
    init(
        coordinator: RTCCallCoordinator,
        application: CallApplication,
        roomId: String,
        isRoomEncrypted: Bool,
        localUserId: String,
        displayName: @escaping @MainActor (UserId) -> String?,
        onEnd: @escaping @MainActor () -> Void,
        isNetworkConnected: @escaping @MainActor () -> Bool = { true },
        networkHealth: @escaping @Sendable () async -> NetworkHealth = {
            NetworkHealth(requestTimeout: LatencyEstimator.initialTimeout, lastResponseAt: Date())
        }
    ) {
        LiveKitLogBridgeInstaller.install()
        self.coordinator = coordinator
        self.callApplication = application
        self.roomID = roomId
        self.isE2eeEnabled = isRoomEncrypted
        self.localUserId = localUserId
        self.displayName = displayName
        self.onEnd = onEnd
        self.isNetworkConnected = isNetworkConnected
        self.networkHealth = networkHealth

        let delegate = Delegate(viewModel: self)
        self.delegate = delegate
        room.add(delegate: delegate)

        if isRoomEncrypted {
            self.keyProvider = Self.makeKeyProvider()
        }
    }

    /// A per-participant key provider matching MSC4195: HKDF-SHA256 key
    /// derivation (LiveKit's Swift default is PBKDF2, which peers would
    /// not match), 128-bit AES keys, a 256-entry keyring for the 0–255 key
    /// indices, and the default `LKFrameEncryptionKey` ratchet salt.
    private static func makeKeyProvider() -> BaseKeyProvider {
        BaseKeyProvider(options: KeyProviderOptions(
            sharedKey: false, ratchetWindowSize: 10, keyRingSize: 256,
            keyDerivationAlgorithm: .hkdf, keySize: .bits128))
    }

    // MARK: - CallViewModelProtocol

    func connect() async throws {
        let signpost = callSignposter.beginInterval("Connect", id: callSignposter.makeSignpostID())
        defer { callSignposter.endInterval("Connect", signpost) }
        state = .connecting
        connectingPhase = String(localized: "Joining call…")
        watchForSleep()
        RelayLog.calls.info(
            "Connecting to call E2EE=\(self.isE2eeEnabled ? "enabled" : "disabled", privacy: .public) room=\(self.roomID, privacy: .private(mask: .hash))"
        )
        // Subscribe before joining: the coordinator activates our first
        // key during the join.
        let events = await coordinator.events()
        eventsTask = Task { [weak self] in
            for await event in events {
                await self?.handle(event)
            }
        }
        var leaveCode = CallApplication.LeaveCode.transportError
        do {
            let snapshot = try await coordinator.join()
            self.snapshot = snapshot
            guard let publishing = snapshot.connections.first(where: \.isPublishing) else {
                throw CallViewModelError.noPublishingConnection
            }
            connectingPhase = String(localized: "Joining call server…")
            // Microphone publish waits until our key is installed: frames
            // reaching peers before it would be undecryptable.
            try await room.connect(
                url: publishing.sfu.url.absoluteString,
                token: publishing.token,
                connectOptions: ConnectOptions(autoSubscribe: true, enableMicrophone: false),
                roomOptions: Self.roomOptions(keyProvider: keyProvider))
            localParticipantID = room.localParticipant.identity?.stringValue
            if isE2eeEnabled {
                connectingPhase = String(localized: "Preparing encryption…")
                try await waitForOwnKey()
                applySenderKeyIndex()
            }
            await reconcileSubscriptions()

            connectingPhase = String(localized: "Starting camera & microphone…")
            leaveCode = CallApplication.LeaveCode.mediaError
            connectingPhase = String(localized: "Starting camera & microphone…")
            await refreshCameras()
            // Prefer the last-used camera if it's still present; otherwise let
            // LiveKit pick the system default.
            if let saved = UserDefaults.standard.string(forKey: selectedCameraDefaultsKey),
                cameraDevicesByID[saved] != nil {
                selectedCameraID = saved
            }
            await refreshAudioInputs()
            // Prefer the last-used microphone if it's still present.
            if let savedAudio = UserDefaults.standard.string(forKey: selectedAudioInputDefaultsKey),
                let device = audioInputsByID[savedAudio] {
                AudioManager.shared.inputDevice = device
                selectedAudioInputID = savedAudio
            }
            try await enableMicrophone()
            // The camera starts only when the user chose to join with video.
            let withVideo = callApplication.intent == .video
            if withVideo {
                let camera = await cameraCapture()
                try await publishingVideo(isScreenShare: false, cameraBitrate: camera.bitrate) { options in
                    try await room.localParticipant.setCamera(
                        enabled: true, captureOptions: camera.options, publishOptions: options)
                }
                // Reflect whichever device actually started so the picker
                // checkmark is correct even when we defaulted.
                if selectedCameraID == nil { selectedCameraID = currentCameraDeviceID() }
            }

            // A hang-up while joining already ended the call.
            if disconnectTask != nil { throw CancellationError() }
            isLocalCameraEnabled = withVideo
            isLocalMicrophoneEnabled = true
            state = .connected
            connectingPhase = nil
            videoTrackRevision += 1

            // Enumerate participants already in the room. LiveKit's
            // `participantDidConnect` only fires for peers who join AFTER
            // us; when we join an in-progress call the existing peers are
            // already in `room.remoteParticipants`, so without this sync
            // the UI would sit on "waiting for participants" and never show
            // them. (When we're the first to join this is a no-op and
            // later joiners arrive via the delegate.)
            syncParticipants(trackChanged: true)

            RelayLog.calls.info(
                "Connected to call SFUs=\(1 + self.subscriptionRooms.count, privacy: .public) room=\(self.roomID, privacy: .private(mask: .hash))"
            )
        } catch {
            // Hanging up while joining disconnects LiveKit under us, so the
            // join step in flight fails (e.g. "connectionState is
            // .disconnected"). That isn't a failure: the hang-up already
            // left the slot and tore the call down.
            if disconnectTask != nil {
                RelayLog.calls.info(
                    "Join stopped by hang-up room=\(self.roomID, privacy: .private(mask: .hash))")
                throw CancellationError()
            }
            // The native WebRTC audio engine returns -9000
            // (kAudioEngineErrorInsufficientDevicePermission) when
            // microphone access is denied. The LiveKit SDK wraps this in a
            // generic message, so surface a clearer description instead.
            let message: String
            if error.localizedDescription.contains("-9000") {
                message = String(localized: "Microphone access was denied. Grant access in System Settings › Privacy & Security.")
            } else {
                message = error.localizedDescription
            }
            state = .failed(message)
            connectingPhase = nil
            RelayLog.calls.error(
                "Call connection failed: \(error.localizedDescription, privacy: .private) room=\(self.roomID, privacy: .private(mask: .hash))"
            )
            await coordinator.leave(reason: RTCLeaveReason(code: leaveCode))
            await tearDown()
            throw error
        }
    }

    // MARK: - Connection health

    /// LiveKit started reconnecting the publishing room.
    fileprivate func mediaConnectionLost() {
        reconnectedNoticeTask?.cancel()
        recentlyReconnected = false
        isReconnecting = true
        if reconnectingSince == nil {
            reconnectingSince = .now
            reconnectingSinceDate = Date()
        }
        if reconnectRevealTask == nil, !isReconnectingVisible {
            reconnectRevealTask = Task { [weak self] in
                try? await Task.sleep(for: CallConnectionNotice.reconnectingRevealDelay)
                // A cancelled reveal was already cleared by whoever ended it.
                guard !Task.isCancelled, let self else { return }
                self.reconnectRevealTask = nil
                guard self.isReconnecting else { return }
                self.isReconnectingVisible = true
            }
        }
        watchReconnect()
    }

    /// While LiveKit reconnects, check once a second whether it has
    /// stalled (see `CallReconnectPolicy`) and rejoin if so. LiveKit can
    /// stay "reconnecting" indefinitely after its server dropped the
    /// session.
    private func watchReconnect() {
        guard reconnectWatchTask == nil else { return }
        reconnectWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isReconnecting, !self.isRejoining,
                    let since = self.reconnectingSince
                else { break }
                let health = await self.networkHealth()
                let answered = (health.lastResponseAt ?? .distantPast) > (self.reconnectingSinceDate ?? .distantFuture)
                if CallReconnectPolicy.isReconnectStuck(
                    reconnectingFor: ContinuousClock.now - since,
                    requestTimeout: health.requestTimeout,
                    isNetworkConnected: self.isNetworkConnected(),
                    homeserverAnsweredSinceReconnecting: answered)
                {
                    self.requestRejoin(reason: "LiveKit reconnect stalled")
                    break
                }
            }
            self?.reconnectWatchTask = nil
        }
    }

    /// The publishing room is connected. After a reconnect, log how long
    /// media was down and confirm recovery for a few seconds.
    fileprivate func mediaConnectionRestored() {
        guard isReconnecting else { return }
        isReconnecting = false
        reconnectWatchTask?.cancel()
        reconnectWatchTask = nil
        if let reconnectingSince {
            let seconds = (ContinuousClock.now - reconnectingSince) / .seconds(1)
            RelayLog.calls.info(
                "Call reconnected after \(seconds, format: .fixed(precision: 1), privacy: .public)s room=\(self.roomID, privacy: .private(mask: .hash))")
        }
        reconnectingSince = nil
        reconnectingSinceDate = nil
        reconnectRevealTask?.cancel()
        reconnectRevealTask = nil
        // Confirm recovery only if the problem was on screen.
        if isReconnectingVisible {
            isReconnectingVisible = false
            showReconnected()
        }
    }

    /// Confirm recovery for a few seconds.
    private func showReconnected() {
        recentlyReconnected = true
        reconnectedNoticeTask?.cancel()
        reconnectedNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.recentlyReconnected = false
        }
    }

    // MARK: - Rejoin

    /// Rejoin the call in place: same window, fresh membership and media
    /// session. Ignored while hanging up or already rejoining.
    fileprivate func requestRejoin(reason: String) {
        guard rejoinTask == nil, disconnectTask == nil, state == .connected else { return }
        RelayLog.calls.warning(
            "Rejoining call: \(reason, privacy: .public) room=\(self.roomID, privacy: .private(mask: .hash))")
        isRejoining = true
        reconnectWatchTask?.cancel()
        reconnectWatchTask = nil
        rejoinTask = Task { [weak self] in
            await self?.rejoinWithBackoff()
        }
    }

    /// Try to rejoin, waiting for a network path before each attempt and
    /// backing off between failures. After `maxRejoinAttempts` the call
    /// is reported as disconnected.
    private func rejoinWithBackoff() async {
        let started = ContinuousClock.now
        for attempt in 0..<CallReconnectPolicy.maxRejoinAttempts {
            while !isNetworkConnected() {
                guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            }
            guard !Task.isCancelled, disconnectTask == nil else { return }
            do {
                try await rejoinOnce()
                let seconds = (ContinuousClock.now - started) / .seconds(1)
                RelayLog.calls.info(
                    "Call rejoined after \(seconds, format: .fixed(precision: 1), privacy: .public)s attempts=\(attempt + 1, privacy: .public) room=\(self.roomID, privacy: .private(mask: .hash))")
                isRejoining = false
                isReconnecting = false
                isReconnectingVisible = false
                reconnectRevealTask?.cancel()
                reconnectRevealTask = nil
                reconnectingSince = nil
                reconnectingSinceDate = nil
                rejoinTask = nil
                showReconnected()
                return
            } catch {
                guard !Task.isCancelled, disconnectTask == nil else { return }
                RelayLog.calls.error(
                    "Rejoin attempt \(attempt + 1, privacy: .public) failed: \(error.localizedDescription, privacy: .public) room=\(self.roomID, privacy: .private(mask: .hash))")
                let timeout = await networkHealth().requestTimeout
                let delay = CallReconnectPolicy.backoff(afterAttempt: attempt, requestTimeout: timeout)
                guard (try? await Task.sleep(for: delay)) != nil else { return }
            }
        }
        guard disconnectTask == nil else { return }
        isRejoining = false
        rejoinTask = nil
        state = .failed(String(localized: "You were disconnected from the call."))
        await coordinator.leave(reason: RTCLeaveReason(code: CallApplication.LeaveCode.transportError))
        await tearDown()
    }

    /// One rejoin: drop the media session tied to the old member ID, join
    /// again through the coordinator, reconnect LiveKit with the new
    /// token, and restore the user's microphone and camera.
    private func rejoinOnce() async throws {
        let signpost = callSignposter.beginInterval("Rejoin", id: callSignposter.makeSignpostID())
        defer { callSignposter.endInterval("Rejoin", signpost) }
        let subscriptions = Array(subscriptionRooms.values)
        subscriptionRooms.removeAll()
        subscriptionKeyProviders.removeAll()
        for subscription in subscriptions { await subscription.disconnect() }
        await room.disconnect()
        ownKey = nil

        let snapshot = try await coordinator.rejoin()
        self.snapshot = snapshot
        guard let publishing = snapshot.connections.first(where: \.isPublishing) else {
            throw CallViewModelError.noPublishingConnection
        }
        try await room.connect(
            url: publishing.sfu.url.absoluteString,
            token: publishing.token,
            connectOptions: ConnectOptions(autoSubscribe: true, enableMicrophone: false),
            roomOptions: Self.roomOptions(keyProvider: keyProvider))
        localParticipantID = room.localParticipant.identity?.stringValue
        if isE2eeEnabled {
            try await waitForOwnKey()
            applySenderKeyIndex()
        }
        await reconcileSubscriptions()
        if isLocalMicrophoneEnabled {
            try await enableMicrophone()
        }
        if isLocalCameraEnabled {
            let camera = await cameraCapture()
            try await publishingVideo(isScreenShare: false, cameraBitrate: camera.bitrate) { options in
                try await room.localParticipant.setCamera(
                    enabled: true, captureOptions: camera.options, publishOptions: options)
            }
        }
        // Disconnecting unpublished the share; the capture kept running.
        if let screenShare, isLocalScreenShareEnabled {
            let track = try await screenShare.makeTrack()
            screenSharePublication = try await publishingVideo(isScreenShare: true) { options in
                try await room.localParticipant.publish(videoTrack: track, options: options)
            }
        }
        syncParticipants(trackChanged: true)
        videoTrackRevision += 1
    }

    // MARK: - Coordinator events

    private func handle(_ event: RTCCallEvent) async {
        switch event {
        case .updated(let snapshot):
            self.snapshot = snapshot
            await reconcileSubscriptions()
            syncParticipants(trackChanged: true)
        case .key(.ownKeyActivated(let key)):
            ownKey = key
            install(key, on: keyProvider)
            applySenderKeyIndex()
        case .key(.remoteKey(let key)):
            remoteKeys["\(key.identity)|\(key.index)"] = key
            install(key, on: keyProvider)
            for provider in subscriptionKeyProviders.values { install(key, on: provider) }
        case .membershipLost(let reason):
            requestRejoin(reason: "Membership lost: \(reason)")
        case .ended(let end):
            // Only a live call is ended from here: our own hang-up already
            // moved to `.disconnected`, and a failed connect to `.failed`.
            guard state == .connected || state == .connecting else { return }
            switch end {
            case .left(_, let code) where code == RTCLeaveReason.Code.slotClosed:
                state = .failed(String(localized: "Calls were turned off in this room."))
            default:
                state = .disconnected
            }
            await tearDown()
        }
    }

    private func install(_ key: RTCMediaKey, on provider: BaseKeyProvider?) {
        provider?.setKey(keyData: key.key, participantId: key.identity, index: Int32(key.index))
    }

    /// Encrypt our outgoing frames with the active key's index.
    private func applySenderKeyIndex() {
        guard let ownKey, let keyProvider else { return }
        if let identity = room.localParticipant.identity?.stringValue, identity != ownKey.identity {
            RelayLog.calls.error(
                "LiveKit identity differs from our MatrixRTC identity; peers cannot map our media room=\(self.roomID, privacy: .private(mask: .hash))")
        }
        keyProvider.setCurrentKeyIndex(Int32(ownKey.index))
    }

    /// Wait for the coordinator to activate our first key, which it does
    /// during the join. Fails rather than publishing unencrypted media.
    private func waitForOwnKey() async throws {
        for _ in 0..<50 where ownKey == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard ownKey != nil else { throw CallViewModelError.missingLocalKey }
    }

    /// Connect to each other SFU members publish on (subscribe only) and
    /// leave SFUs no one publishes on any more.
    private func reconcileSubscriptions() async {
        guard let snapshot, room.connectionState == .connected, let delegate else { return }
        let signpost = callSignposter.beginInterval(
            "Reconcile Subscriptions", id: callSignposter.makeSignpostID())
        defer { callSignposter.endInterval("Reconcile Subscriptions", signpost) }
        let wanted = Dictionary(
            snapshot.connections.filter { !$0.isPublishing }.map { ($0.sfu.url, $0) },
            uniquingKeysWith: { first, _ in first })
        for (url, subscription) in subscriptionRooms where wanted[url] == nil {
            subscriptionRooms[url] = nil
            subscriptionKeyProviders[url] = nil
            await subscription.disconnect()
        }
        for (url, connection) in wanted where subscriptionRooms[url] == nil {
            let subscription = LiveKit.Room()
            subscription.add(delegate: delegate)
            let provider = isE2eeEnabled ? Self.makeKeyProvider() : nil
            for key in remoteKeys.values { install(key, on: provider) }
            subscriptionRooms[url] = subscription
            subscriptionKeyProviders[url] = provider
            do {
                try await subscription.connect(
                    url: connection.sfu.url.absoluteString,
                    token: connection.token,
                    connectOptions: ConnectOptions(autoSubscribe: true, enableMicrophone: false),
                    roomOptions: Self.roomOptions(keyProvider: provider))
            } catch {
                RelayLog.calls.warning(
                    "Could not subscribe on a member's SFU; their media is unavailable: \(error.localizedDescription, privacy: .private) room=\(self.roomID, privacy: .private(mask: .hash))")
                subscriptionRooms[url] = nil
                subscriptionKeyProviders[url] = nil
            }
        }
        syncParticipants(trackChanged: true)
    }

    private static func roomOptions(keyProvider: BaseKeyProvider?) -> RoomOptions {
        RoomOptions(
            defaultVideoPublishOptions: videoPublishOptions(isScreenShare: false),
            defaultAudioPublishOptions: AudioPublishOptions(dtx: true, red: false),
            adaptiveStream: true,
            dynacast: true,
            encryptionOptions: keyProvider.map { EncryptionOptions(keyProvider: $0, encryptionType: .gcm) },
            // Video statistics, logged by the delegate, explain what each
            // side actually sends and receives.
            reportRemoteTrackStatistics: true)
    }

    private func tearDown() async {
        sleepTask?.cancel()
        sleepTask = nil
        await stopScreenShare()
        eventsTask?.cancel()
        eventsTask = nil
        ownKey = nil
        remoteKeys.removeAll()
        let subscriptions = Array(subscriptionRooms.values)
        subscriptionRooms.removeAll()
        subscriptionKeyProviders.removeAll()
        for subscription in subscriptions { await subscription.disconnect() }
        await room.disconnect()
        onEnd()
    }

    /// End a call nobody joined because the people rung declined or
    /// didn't answer, saying so instead of waiting on.
    func endUnansweredCall(_ message: String) async {
        guard state == .connected || state == .connecting, participants.isEmpty,
              disconnectTask == nil
        else { return }
        RelayLog.calls.info("Ending unanswered call room=\(self.roomID, privacy: .private(mask: .hash))")
        state = .ended(message)
        await disconnect()
    }

    /// Publish the microphone, retrying once if it times out. Starting
    /// macOS voice processing can take about as long as LiveKit's publish
    /// timeout (5 s), so a first attempt sometimes misses it.
    private func enableMicrophone() async throws {
        do {
            try await room.localParticipant.setMicrophone(enabled: true)
        } catch let error as LiveKitError where error.type == .timedOut {
            RelayLog.calls.info("Microphone publish timed out; retrying room=\(self.roomID, privacy: .private(mask: .hash))")
            try await room.localParticipant.setMicrophone(enabled: true)
        }
    }

    func disconnect() async {
        if let disconnectTask {
            await disconnectTask.value
            return
        }
        let task = Task { await performDisconnect() }
        disconnectTask = task
        await task.value
    }

    private func performDisconnect() async {
        rejoinTask?.cancel()
        rejoinTask = nil
        reconnectWatchTask?.cancel()
        reconnectWatchTask = nil
        isRejoining = false
        RelayLog.calls.info(
            "Disconnected from call room=\(self.roomID, privacy: .private(mask: .hash))"
        )
        // Update UI state immediately — SwiftUI re-renders to the
        // disconnected state while the awaited cleanup runs. An explained
        // ending keeps its overlay up until the user dismisses it.
        switch state {
        case .ended, .leftForSleep: break
        default: state = .disconnected
        }
        connectingPhase = nil
        participants = []
        isLocalCameraEnabled = false
        isLocalMicrophoneEnabled = false
        localParticipantID = nil
        videoViewCache.removeAll()
        // Stop all captions before LiveKit unsubscribes the audio tracks
        // from under us — the renderers must be removed first.
        await stopAllCaptionTranscribers()
        isCaptionsEnabled = false

        // Leave the slot so peers see us go at once (the delayed leave
        // would otherwise fire later). Capped so a slow homeserver never
        // stalls the UI; the leave continues in the background.
        let coordinator = self.coordinator
        await Self.runWithTimeout(seconds: 2) {
            await coordinator.leave()
        }
        await tearDown()
    }

    // MARK: - Sleep

    /// A call can't continue through sleep, and the sleeping Mac can't
    /// say goodbye: peers would see a frozen tile until the SFU timed us
    /// out, and on wake the call would rejoin with the camera and
    /// microphone on, however long the Mac slept. So leave as it goes to
    /// sleep and let the user rejoin. This is the sleep notification, not
    /// the lid: a Mac closed on an external display stays awake and keeps
    /// the call.
    private func watchForSleep() {
        guard sleepTask == nil else { return }
        sleepTask = Task { [weak self] in
            let sleeps = NSWorkspace.shared.notificationCenter.notifications(
                named: NSWorkspace.willSleepNotification)
            for await _ in sleeps {
                await self?.leaveForSleep()
                break
            }
        }
    }

    private func leaveForSleep() async {
        guard disconnectTask == nil, state == .connected || state == .connecting else { return }
        RelayLog.calls.info("Leaving call: system sleep room=\(self.roomID, privacy: .private(mask: .hash))")
        state = .leftForSleep
        // The SFUs first: leaving is one message on sockets that are
        // already open, and it removes our tile for everyone at once. The
        // Matrix leave that follows needs a request the Mac may not finish
        // before it sleeps; the delayed leave ends the membership if not.
        // Set as the hang-up at once, so a join in flight sees one.
        let subscriptions = Array(subscriptionRooms.values)
        let task = Task {
            for subscription in subscriptions { await subscription.disconnect() }
            await room.disconnect()
            await performDisconnect()
        }
        disconnectTask = task
        await task.value
    }

    /// Runs `work` and returns when it completes or after `seconds`,
    /// whichever comes first. The work continues in the background after
    /// the timeout; the caller just stops waiting.
    nonisolated private static func runWithTimeout(
        seconds: TimeInterval,
        _ work: @Sendable @escaping () async -> Void
    ) async {
        let workTask: Task<Void, Never> = Task.detached(priority: .userInitiated) {
            await work()
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await workTask.value }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
            }
            await group.next()
            group.cancelAll()
        }
    }

    func toggleCamera() async throws {
        let enabled = !isLocalCameraEnabled
        if enabled {
            let camera = await cameraCapture()
            try await publishingVideo(isScreenShare: false, cameraBitrate: camera.bitrate) { options in
                try await room.localParticipant.setCamera(
                    enabled: true, captureOptions: camera.options, publishOptions: options)
            }
        } else {
            try await room.localParticipant.setCamera(enabled: false)
        }
        isLocalCameraEnabled = enabled
        if enabled, selectedCameraID == nil { selectedCameraID = currentCameraDeviceID() }
        // MSC4196: the membership's intent follows whether we send video.
        callApplication.intent = enabled ? .video : .audio
        let application = callApplication
        let coordinator = self.coordinator
        Task { try? await coordinator.update(application: application) }
        if let localID = localParticipantID {
            videoViewCache.removeValue(forKey: localID)
        }
        videoTrackRevision += 1
    }

    func toggleScreenShare() async throws {
        if screenShare != nil {
            await stopScreenShare()
            return
        }
        guard state == .connected else { return }
        let controller = ScreenShareController()
        screenShare = controller
        do {
            let track = try await controller.start()
            // Stopped, or the call ended, while the picker was up.
            guard screenShare === controller else {
                await controller.stop()
                return
            }
            screenSharePublication = try await publishingVideo(isScreenShare: true) { options in
                try await room.localParticipant.publish(videoTrack: track, options: options)
            }
        } catch {
            if screenShare === controller { await stopScreenShare() }
            if error is CancellationError { return }
            RelayLog.calls.error(
                "Screen share failed: \(error.localizedDescription, privacy: .public) room=\(self.roomID, privacy: .private(mask: .hash))")
            throw error
        }
        isLocalScreenShareEnabled = true
        videoTrackRevision += 1
        RelayLog.calls.info("Started screen share room=\(self.roomID, privacy: .private(mask: .hash))")
        screenShareEventsTask = Task { [weak self] in
            for await event in controller.events {
                switch event {
                case .stopped:
                    await self?.stopScreenShare()
                case .presenterOverlay(let isOn):
                    self?.isPresenterOverlayOn = isOn
                    RelayLog.calls.info("Presenter Overlay \(isOn ? "on" : "off", privacy: .public)")
                }
            }
        }
    }

    // MARK: - Video codec

    /// Options sending a camera or screen share in the codec chosen in
    /// Settings (``CallVideoFormat``), or `codec`. The call server forwards
    /// video as sent, so VP8 is offered as a backup it can ask for when a
    /// viewer can't decode the chosen codec. A camera with a
    /// `cameraBitrate` is sent at up to that rate.
    private static func videoPublishOptions(
        isScreenShare: Bool, cameraBitrate: Int? = nil, codec: VideoCodec? = nil
    ) -> VideoPublishOptions {
        let format = CallVideoFormat.current
        let codec = codec ?? VideoCodec.from(name: format.codecName) ?? .vp8
        // Hardware-encoded cameras send up to 4K, so their lower simulcast
        // layers are 360p and 720p rather than LiveKit's 180p and 360p:
        // mid-size tiles don't drop to 360p.
        let layers: [VideoParameters] = !isScreenShare && cameraBitrate != nil
            ? [360, 720].compactMap { height in
                format.cameraBitrate(height: height).map {
                    VideoParameters(
                        dimensions: Dimensions(width: Int32(height * 16 / 9), height: Int32(height)),
                        encoding: VideoEncoding(maxBitrate: $0, maxFps: 30))
                }
            }
            : []
        return VideoPublishOptions(
            encoding: cameraBitrate.map { VideoEncoding(maxBitrate: $0, maxFps: 30) },
            simulcastLayers: layers,
            preferredCodec: codec,
            preferredBackupCodec: codec == .vp8 ? nil : .vp8)
    }

    /// Runs `publish` with the chosen codec's options, and again with VP8's
    /// if the call server hasn't enabled that codec.
    @discardableResult
    private func publishingVideo<Result>(
        isScreenShare: Bool, cameraBitrate: Int? = nil, _ publish: (VideoPublishOptions) async throws -> Result
    ) async throws -> Result {
        let signpost = callSignposter.beginInterval(
            "Publish Video", id: callSignposter.makeSignpostID(), "screenShare=\(isScreenShare)")
        defer { callSignposter.endInterval("Publish Video", signpost) }
        let options = Self.videoPublishOptions(isScreenShare: isScreenShare, cameraBitrate: cameraBitrate)
        do {
            return try await publish(options)
        } catch let error as LiveKitError where error.type == .codecNotSupported && options.preferredCodec != .vp8 {
            RelayLog.calls.warning(
                "Call server doesn't support \(options.preferredCodec?.name ?? "", privacy: .public); sending VP8 room=\(self.roomID, privacy: .private(mask: .hash))")
            return try await publish(Self.videoPublishOptions(isScreenShare: isScreenShare, codec: .vp8))
        }
    }

    /// Ends the share and unpublishes it. Safe when not sharing.
    private func stopScreenShare() async {
        guard let controller = screenShare else { return }
        screenShare = nil
        screenShareEventsTask?.cancel()
        screenShareEventsTask = nil
        isPresenterOverlayOn = false
        await controller.stop()
        if let publication = screenSharePublication {
            screenSharePublication = nil
            try? await room.localParticipant.unpublish(publication: publication)
        }
        if isLocalScreenShareEnabled {
            isLocalScreenShareEnabled = false
            videoTrackRevision += 1
            RelayLog.calls.info("Stopped screen share room=\(self.roomID, privacy: .private(mask: .hash))")
        }
    }

    func refreshCameras() async {
        let devices = (try? await CameraCapturer.captureDevices()) ?? []
        var byID: [String: AVCaptureDevice] = [:]
        var list: [CameraDevice] = []
        for device in devices {
            byID[device.uniqueID] = device
            list.append(CameraDevice(
                id: device.uniqueID,
                name: device.localizedName,
                kind: Self.cameraKind(for: device)
            ))
        }
        cameraDevicesByID = byID
        availableCameras = list
    }

    func selectCamera(_ device: CameraDevice) async throws {
        guard let avDevice = cameraDevicesByID[device.id] else { return }
        selectedCameraID = device.id
        UserDefaults.standard.set(device.id, forKey: selectedCameraDefaultsKey)
        // Switch the device on the capturer whenever one exists — even when the
        // camera is muted/off, LiveKit keeps the capturer around, so we must
        // retarget it now rather than relying on a later setCamera(enabled:)
        // (which unmutes the existing track and would keep the old device,
        // leaving the self-view out of sync with the menu). If no capturer
        // exists (track fully unpublished), the stored selection is applied on
        // the next enable via selectedCameraCaptureOptions().
        if let publication = room.localParticipant.localVideoTracks.first(where: { $0.source == .camera }),
            let track = publication.track as? LocalVideoTrack,
            let capturer = track.capturer as? CameraCapturer {
            // The new camera may capture larger or smaller; the bitrate
            // stays as published until the camera is next turned on.
            let size = CallVideoFormat.current.cameraCaptureSize(from: Self.formats(of: avDevice))
            let newOptions = capturer.options.copyWith(
                device: .value(avDevice as AVCaptureDevice?),
                dimensions: size.map { .value(Dimensions(width: Int32($0.width), height: Int32($0.height))) } ?? .absent)
            _ = try await capturer.set(options: newOptions)
            if let localID = localParticipantID {
                videoViewCache.removeValue(forKey: localID)
            }
            videoTrackRevision += 1
        }
        RelayLog.calls.info(
            "Camera input selected camera=\(device.name, privacy: .private) [\(String(describing: device.kind), privacy: .public)] room=\(self.roomID, privacy: .private(mask: .hash))"
        )
    }

    /// The chosen camera (else the first, as LiveKit would pick), captured
    /// in its largest 30 fps format the video format allows, and the
    /// bitrate to send that size at.
    private func cameraCapture() async -> (options: CameraCaptureOptions, bitrate: Int?) {
        let device = if let id = selectedCameraID, let device = cameraDevicesByID[id] {
            device
        } else {
            (try? await CameraCapturer.captureDevices())?.first
        }
        let format = CallVideoFormat.current
        let size = device.flatMap { format.cameraCaptureSize(from: Self.formats(of: $0)) }
        let height = size?.height ?? 720
        return (
            CameraCaptureOptions(
                device: device,
                dimensions: Dimensions(width: Int32(size?.width ?? 1280), height: Int32(height))),
            format.cameraBitrate(height: height))
    }

    /// The sizes and top frame rates `device` captures at.
    private static func formats(of device: AVCaptureDevice) -> [CameraFormat] {
        device.formats.map { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return CameraFormat(
                width: Int(size.width), height: Int(size.height),
                maxFrameRate: format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0)
        }
    }

    /// The `uniqueID` of the camera the local video track is currently
    /// capturing from, if any.
    private func currentCameraDeviceID() -> String? {
        guard let publication = room.localParticipant.localVideoTracks.first(where: { $0.source == .camera }),
            let track = publication.track as? LocalVideoTrack,
            let capturer = track.capturer as? CameraCapturer else { return nil }
        return capturer.device?.uniqueID
    }

    private static func cameraKind(for device: AVCaptureDevice) -> CameraDevice.Kind {
        switch device.deviceType {
        case .builtInWideAngleCamera: return .builtIn
        case .continuityCamera: return .continuity
        case .external: return .external
        default: return .unknown
        }
    }

    func refreshAudioInputs() async {
        let devices = AudioManager.shared.inputDevices
        var byID: [String: AudioDevice] = [:]
        var list: [AudioInputDevice] = []
        var indexByName: [String: Int] = [:]
        for device in devices {
            byID[device.deviceId] = device
            if let idx = indexByName[device.name] {
                // Bluetooth inputs like AirPods register several CoreAudio
                // device objects under one name. Collapse them to a single
                // entry (matching System Settings); prefer the default
                // object's id as the representative so selecting it routes
                // correctly.
                if device.isDefault {
                    list[idx] = AudioInputDevice(id: device.deviceId, name: device.name)
                }
            } else {
                indexByName[device.name] = list.count
                list.append(AudioInputDevice(id: device.deviceId, name: device.name))
            }
        }
        audioInputsByID = byID
        availableAudioInputs = list
        // Reflect the active device as its deduped (by-name) representative so
        // the checkmark matches a list entry even when the live id was one of
        // the collapsed duplicates.
        let currentName = AudioManager.shared.inputDevice.name
        selectedAudioInputID = list.first(where: { $0.name == currentName })?.id
    }

    func selectAudioInput(_ device: AudioInputDevice) async throws {
        // Update the UI immediately, then do the actual switch off the main
        // actor: LiveKit's AudioManager retargets the audio device module
        // synchronously, which on Bluetooth rebuilds the whole engine and can
        // block for seconds. Only the deviceId (Sendable) crosses the
        // boundary — AudioDevice is a non-Sendable class.
        selectedAudioInputID = device.id
        UserDefaults.standard.set(device.id, forKey: selectedAudioInputDefaultsKey)
        let deviceId = device.id
        await Task.detached(priority: .userInitiated) {
            guard let avDevice = AudioManager.shared.inputDevices
                .first(where: { $0.deviceId == deviceId }) else { return }
            AudioManager.shared.inputDevice = avDevice
        }.value
        RelayLog.calls.info(
            "Audio input selected microphone=\(device.name, privacy: .private) room=\(self.roomID, privacy: .private(mask: .hash))"
        )
    }

    func toggleMicrophone() async throws {
        let enabled = !isLocalMicrophoneEnabled
        try await room.localParticipant.setMicrophone(enabled: enabled)
        isLocalMicrophoneEnabled = enabled
    }

    // MARK: - Captions

    func setCaptionsEnabled(_ enabled: Bool) async {
        guard enabled != isCaptionsEnabled else { return }
        isCaptionsEnabled = enabled

        if enabled {
            // Attach to every currently-subscribed remote audio track. New
            // tracks subscribed after this point are picked up via the
            // didSubscribeTrack delegate callback.
            for participant in allRemoteParticipants {
                guard let identity = participant.identity?.stringValue else { continue }
                // Captions transcribe speech, not a shared screen's audio.
                for publication in participant.audioTracks where publication.source == .microphone {
                    guard let track = publication.track as? RemoteAudioTrack else { continue }
                    await attachCaptionTranscriber(to: track, identity: identity, trackSid: publication.sid)
                }
            }
        } else {
            await stopAllCaptionTranscribers()
        }
    }

    /// Creates a `CaptionTranscriber` for `identity`, attaches it to `track`,
    /// and starts the analyzer in the background.
    ///
    /// If a transcriber already exists for this identity: when it's bound to
    /// the *same* track this is a redundant attach and is a no-op; when it's
    /// bound to a *different* track — a leave→rejoin that reuses the identity —
    /// the stale one is torn down first so the rejoined participant gets a
    /// fresh, running transcriber. Without this, the rejoin would hit the old
    /// early-return and get no captions.
    private func attachCaptionTranscriber(to track: RemoteAudioTrack, identity: String, trackSid: Track.Sid) async {
        if captionTranscribers[identity] != nil {
            if captionTrackSids[identity] == trackSid { return }
            await detachCaptionTranscriber(identity: identity)
        }
        let transcriber = CaptionTranscriber(
            participantId: identity,
            onUpdate: { [weak self] text, isFinal in
                Task { @MainActor [weak self] in
                    self?.applyCaption(participantId: identity, text: text, isFinal: isFinal)
                }
            }
        )
        captionTranscribers[identity] = transcriber
        captionTrackSids[identity] = trackSid
        track.add(audioRenderer: transcriber)
        Task {
            do {
                try await transcriber.start()
            } catch {
                RelayLog.calls.warning(
                    "Caption transcriber start failed identity=\(identity, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private) room=\(self.roomID, privacy: .private(mask: .hash))"
                )
            }
        }
    }

    /// Detaches and stops the transcriber (if any) for `identity` from every
    /// remote audio track that participant is publishing. Removes any cached
    /// caption text and cancels the fade timer.
    ///
    /// When `ifTrackSid` is supplied, the detach only happens if the active
    /// transcriber is bound to that track — so a late unsubscribe for an old
    /// track can't tear down a transcriber that already belongs to a newer
    /// track (a reused identity after a rejoin).
    private func detachCaptionTranscriber(identity: String, ifTrackSid: Track.Sid? = nil) async {
        if let ifTrackSid, captionTrackSids[identity] != ifTrackSid { return }
        guard let transcriber = captionTranscribers.removeValue(forKey: identity) else { return }
        captionTrackSids.removeValue(forKey: identity)
        for participant in allRemoteParticipants where participant.identity?.stringValue == identity {
            for publication in participant.audioTracks {
                if let track = publication.track as? RemoteAudioTrack {
                    track.remove(audioRenderer: transcriber)
                }
            }
        }
        await transcriber.stop()
        captionFadeTasks.removeValue(forKey: identity)?.cancel()
        captionVolatileDebounceTasks.removeValue(forKey: identity)?.cancel()
        captionStates.removeValue(forKey: identity)
        captions.removeValue(forKey: identity)
    }

    /// Tears down every active transcriber. Used by the captions toggle and
    /// by `disconnect()`.
    private func stopAllCaptionTranscribers() async {
        let identities = Array(captionTranscribers.keys)
        for identity in identities {
            await detachCaptionTranscriber(identity: identity)
        }
        captionTrackSids.removeAll()
        captions.removeAll()
        captionStates.removeAll()
        for task in captionFadeTasks.values { task.cancel() }
        captionFadeTasks.removeAll()
        for task in captionVolatileDebounceTasks.values { task.cancel() }
        captionVolatileDebounceTasks.removeAll()
    }

    /// Tears down the transcriber for `identity` only if that participant is no
    /// longer in the room. Used by `participantDidDisconnect` so a leave→rejoin
    /// that reuses the identity doesn't tear down the freshly-attached
    /// transcriber for the new session.
    private func detachCaptionTranscriberIfGone(identity: String) async {
        let stillPresent = allRemoteParticipants.contains {
            $0.identity?.stringValue == identity
        }
        guard !stillPresent else { return }
        await detachCaptionTranscriber(identity: identity)
    }

    /// Pushes a transcription update into the observable `captions` map. For
    /// volatile (non-final) results the text is updated continuously; for
    /// final results we additionally schedule a fade-out so a stale caption
    /// doesn't linger after the speaker stops.
    /// Entry point from `CaptionTranscriber`'s result stream. Debounces
    /// volatile updates so the displayed text revises at most once per
    /// debounce window; finals supersede pending volatiles and apply
    /// immediately.
    @MainActor
    private func applyCaption(participantId: String, text: String, isFinal: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Any new event supersedes a pending debounced volatile.
        captionVolatileDebounceTasks.removeValue(forKey: participantId)?.cancel()

        if isFinal {
            commitCaption(participantId: participantId, text: trimmed, isFinal: true)
            return
        }

        // Volatile — schedule a debounced commit. Subsequent volatile
        // updates within the window cancel and replace this one, so the
        // UI only sees the *latest* partial after the recognizer has
        // settled for at least the debounce delay.
        let delay = Self.captionVolatileDebounceDelay
        let task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self else { return }
                self.captionVolatileDebounceTasks.removeValue(forKey: participantId)
                self.commitCaption(participantId: participantId, text: trimmed, isFinal: false)
            }
        }
        captionVolatileDebounceTasks[participantId] = task
    }

    /// Applies a caption update to the rolling buffer + observable state.
    /// Called either directly (for finals) or via the debounce timer (for
    /// volatiles).
    @MainActor
    private func commitCaption(participantId: String, text: String, isFinal: Bool) {
        let trimmed = text

        // Speech content stays out of the log — record only the metadata so we
        // can verify the audio→speech pipeline without leaking captions.
        RelayLog.calls.debug(
            "Caption update identity=\(participantId, privacy: .private(mask: .hash)) isFinal=\(isFinal, privacy: .public) chars=\(trimmed.count, privacy: .public) room=\(self.roomID, privacy: .private(mask: .hash))"
        )

        // Rolling-buffer model:
        // - Volatile result → replace `volatile`. The same utterance keeps
        //   being revised in place as the speaker continues.
        // - Final result → append to `history` (with a space separator)
        //   and clear `volatile` to make room for the next utterance.
        // - Cap history from the head so it can't grow unbounded.
        var state = captionStates[participantId] ?? CaptionState()
        if isFinal {
            if state.history.isEmpty {
                state.history = trimmed
            } else {
                state.history += " " + trimmed
            }
            if state.history.count > Self.captionHistoryMaxChars {
                state.history = String(state.history.suffix(Self.captionHistoryMaxChars))
            }
            state.volatile = ""
        } else {
            state.volatile = trimmed
        }
        captionStates[participantId] = state
        captions[participantId] = state.displayText
        callSignposter.emitEvent("Caption Update")

        // Idle-based fade with Netflix-style reading-rate scaling. Reset
        // on every update (volatile OR final). The hold time after the
        // speaker stops scales with how much text is on screen — a single
        // short word clears in ~1s, a packed 2-line block stays for ~5s,
        // and we never go below 5⁄6s or above 7s.
        captionFadeTasks[participantId]?.cancel()
        let displayChars = Double(state.displayText.count)
        let readSeconds = displayChars / Self.captionReadCharsPerSecond
        let holdSeconds = min(Self.captionMaxHoldSeconds,
                              max(Self.captionMinHoldSeconds, readSeconds))
        let delay = Duration.seconds(holdSeconds)
        captionFadeTasks[participantId] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self else { return }
                self.captions.removeValue(forKey: participantId)
                self.captionStates.removeValue(forKey: participantId)
                self.captionFadeTasks.removeValue(forKey: participantId)
            }
        }
    }

    func videoAspectRatio(for participantID: String) -> CGFloat? {
        guard let publication = videoPublication(for: participantID),
            !publication.isMuted,
            let track = publication.track as? VideoTrack else {
            return nil
        }
        if let remotePub = publication as? RemoteTrackPublication, !remotePub.isSubscribed {
            return nil
        }
        guard let dim = track.dimensions, dim.height > 0 else { return nil }
        return CGFloat(dim.width) / CGFloat(dim.height)
    }

    func makeVideoView(for participantID: String) -> AnyView? {
        let (identity, feed) = CallParticipant.parse(participantID)
        let isLocal = room.localParticipant.identity?.stringValue == identity

        guard let publication = videoPublication(for: participantID),
            !publication.isMuted,
            let track = publication.track as? VideoTrack
        else {
            videoViewCache.removeValue(forKey: participantID)
            return nil
        }

        // For remote tracks, verify the track is actually subscribed.
        if let remotePub = publication as? RemoteTrackPublication, !remotePub.isSubscribed {
            videoViewCache.removeValue(forKey: participantID)
            return nil
        }

        // Return the cached view if the underlying VideoTrack is unchanged,
        // preventing SwiftUI from tearing down and recreating the Metal renderer.
        let trackID = ObjectIdentifier(track)
        if let cached = videoViewCache[participantID], cached.trackObjectID == trackID {
            return cached.view
        }

        // Our camera is mirrored like a mirror; a shared screen never is.
        // Screens fit rather than fill, so shared text isn't cropped.
        let view = AnyView(
            SwiftUIVideoView(track,
                layoutMode: feed == .screen ? .fit : .fill,
                mirrorMode: isLocal && feed == .camera ? .mirror : .off)
        )
        videoViewCache[participantID] = (trackObjectID: trackID, view: view)
        return view
    }

    // MARK: - Participant Sync

    /// Remote participants on every SFU we are connected to.
    private var allRemoteParticipants: [RemoteParticipant] {
        Array(room.remoteParticipants.values)
            + subscriptionRooms.values.flatMap { $0.remoteParticipants.values }
    }

    /// The participant with `identity`: ourselves, else the instance
    /// publishing media when a member appears on several SFUs.
    private func participant(identity: String) -> Participant? {
        if room.localParticipant.identity?.stringValue == identity { return room.localParticipant }
        let matches = allRemoteParticipants.filter { $0.identity?.stringValue == identity }
        return matches.first { !$0.trackPublications.isEmpty } ?? matches.first
    }

    /// The video publication the feed `feedID` shows: the participant's
    /// screen share, or their camera.
    private func videoPublication(for feedID: String) -> TrackPublication? {
        let (identity, feed) = CallParticipant.parse(feedID)
        let videoTracks = participant(identity: identity)?.videoTracks ?? []
        return switch feed {
        case .screen: videoTracks.first { $0.source == .screenShareVideo }
        case .camera: videoTracks.first { $0.source != .screenShareVideo }
        }
    }

    /// Re-syncs the ``participants`` array from the room's remote participants.
    /// - Parameter trackChanged: When `true`, also bumps ``videoTrackRevision``
    ///   to trigger video view updates. Pass `false` for cosmetic-only changes
    ///   (e.g. speaking indicators) to avoid disrupting the video renderer.
    fileprivate func syncParticipants(trackChanged: Bool = false) {
        let signpost = callSignposter.beginInterval(
            "Sync Participants", id: callSignposter.makeSignpostID(), "trackChanged=\(trackChanged)")
        defer { callSignposter.endInterval("Sync Participants", signpost) }
        if trackChanged { videoTrackRevision += 1 }

        // A member subscribing on our SFU also appears there without
        // tracks; prefer the instance that publishes media.
        var byIdentity: [String: RemoteParticipant] = [:]
        for participant in allRemoteParticipants {
            guard let id = participant.identity?.stringValue else { continue }
            if let existing = byIdentity[id], !existing.trackPublications.isEmpty { continue }
            byIdentity[id] = participant
        }
        let newParticipants = byIdentity.keys.sorted().flatMap { id -> [CallParticipant] in
            guard let participant = byIdentity[id] else { return [] }
            let member = snapshot?.member(forParticipantIdentity: id)
            let camera = CallParticipant(
                id: id,
                displayName: member.flatMap { displayName($0.sender) ?? $0.sender.value }
                    ?? participant.name,
                isCameraEnabled: participant.isCameraEnabled(),
                isMicrophoneEnabled: participant.isMicrophoneEnabled(),
                isSpeaking: participant.isSpeaking,
                // MSC4143: streams with no matching member may be an
                // eavesdropper or impersonator; flag them to the user.
                isUnmapped: member == nil,
                // Only meaningful when the call is end-to-end encrypted.
                exposesE2EE: isE2eeEnabled && member?.member.application
                    .flatMap(CallApplication.init)?
                    .supports(CallApplication.Capability.exposesE2EE) == true
            )
            // A shared screen is a feed of its own, after the camera.
            return participant.isScreenShareEnabled() ? [camera, camera.screenFeed()] : [camera]
        }

        // Prune video view cache for participants who have left.
        if trackChanged {
            let activeIDs = Set(newParticipants.map(\.id))
            for key in videoViewCache.keys where key != localParticipantID && !activeIDs.contains(key) {
                videoViewCache.removeValue(forKey: key)
            }
        }

        // Only write to the observed `participants` property when the array
        // actually changed. The LiveKit `didUpdateSpeakingParticipants`
        // callback fires continuously during active audio, and every write
        // to an `@Observable` property invalidates downstream SwiftUI views
        // regardless of value equality — which can push NSHostingView into
        // an unbounded "Update Constraints in Window" loop and crash.
        if participants != newParticipants {
            participants = newParticipants
        }
    }

    // MARK: - Delegate Bridge

    /// Bridges `RoomDelegate` callbacks — which arrive on an unspecified thread — onto
    /// the main actor so that `CallViewModel`'s `@Observable` state is always mutated
    /// safely.  The class is `@unchecked Sendable` because `viewModel` is a weak reference
    /// that is only read inside `Task { @MainActor in … }` blocks.
    ///
    /// Also conforms to ``TrackDelegate`` so it can observe per-track
    /// dimension changes (e.g. a remote rotating their camera, simulcast
    /// layer changes). LiveKit's `RoomDelegate` does not surface those.
    private final class Delegate: NSObject, RoomDelegate, TrackDelegate, @unchecked Sendable {
        weak var viewModel: CallViewModel?

        init(viewModel: CallViewModel) {
            self.viewModel = viewModel
            super.init()
        }

        /// Bumps `videoTrackRevision` whenever a track's dimensions change,
        /// so SwiftUI tiles re-read `videoAspectRatio(for:)`.
        func track(_ track: VideoTrack, didUpdateDimensions dimensions: Dimensions?) {
            Task { @MainActor [weak viewModel] in
                viewModel?.videoTrackRevision += 1
            }
        }

        /// When each video track's statistics were last logged.
        private let statisticsLoggedAt = Mutex<[ObjectIdentifier: ContinuousClock.Instant]>([:])
        /// Each RTP stream's byte count and timestamp (µs) when last
        /// logged, to measure the bitrate it actually carried.
        private let streamBytes = Mutex<[String: (bytes: UInt64, timestamp: Double)]>([:])

        /// Kilobits per second `stream` carried since it was last logged.
        private func measuredKbps(_ id: String, bytes: UInt64?, timestamp: Double) -> Int? {
            guard let bytes else { return nil }
            let previous = streamBytes.withLock { $0.updateValue((bytes, timestamp), forKey: id) }
            guard let previous, timestamp > previous.timestamp, bytes >= previous.bytes else { return nil }
            // Bits per microsecond are megabits per second.
            return Int(Double(bytes - previous.bytes) * 8 * 1000 / (timestamp - previous.timestamp))
        }

        /// Logs what each video track sends or receives every ten seconds:
        /// resolution, frame rate, codec and coder, and for sending, the
        /// target bitrate and what limits quality (CPU or bandwidth).
        /// WebRTC reports whether VideoToolbox encodes in hardware, but not
        /// whether it decodes in hardware, so only the encoder says.
        func track(
            _ track: Track, didUpdateStatistics statistics: TrackStatistics,
            simulcastStatistics: [VideoCodec: TrackStatistics]
        ) {
            guard track.kind == .video else { return }
            callSignposter.emitEvent("Video Statistics")
            let isDue = statisticsLoggedAt.withLock { loggedAt in
                let now = ContinuousClock.now
                guard loggedAt[ObjectIdentifier(track)].map({ $0.duration(to: now) >= .seconds(10) }) ?? true
                else { return false }
                loggedAt[ObjectIdentifier(track)] = now
                return true
            }
            guard isDue else { return }
            let codec = statistics.codec.first?.mimeType ?? "?"
            let source = String(describing: track.source)
            for stream in statistics.outboundRtpStream {
                let sent = measuredKbps(stream.id, bytes: stream.bytesSent, timestamp: stream.timestamp)
                RelayLog.calls.info(
                    "Sending \(source, privacy: .public) layer=\(stream.rid ?? "-", privacy: .public) active=\(stream.active.map(String.init) ?? "?", privacy: .public) \(stream.frameWidth ?? 0)x\(stream.frameHeight ?? 0) \(Int(stream.framesPerSecond ?? 0)) fps target=\(Int((stream.targetBitrate ?? 0) / 1000)) kbps sent=\(sent.map(String.init) ?? "?", privacy: .public) kbps limit=\(stream.qualityLimitationReason?.rawValue ?? "?", privacy: .public) codec=\(codec, privacy: .public) encoder=\(stream.encoderImplementation ?? "?", privacy: .public) hardware=\(stream.powerEfficientEncoder.map(String.init) ?? "?", privacy: .public)")
            }
            for stream in statistics.inboundRtpStream {
                let received = measuredKbps(stream.id, bytes: stream.bytesReceived, timestamp: stream.timestamp)
                RelayLog.calls.info(
                    "Receiving \(source, privacy: .public) \(stream.frameWidth ?? 0)x\(stream.frameHeight ?? 0) \(Int(stream.framesPerSecond ?? 0)) fps received=\(received.map(String.init) ?? "?", privacy: .public) kbps dropped=\(stream.framesDropped ?? 0) freezes=\(stream.freezeCount ?? 0) codec=\(codec, privacy: .public) decoder=\(stream.decoderImplementation ?? "?", privacy: .public)")
            }
        }

        /// Attaches `self` as a `TrackDelegate` on a publication's underlying
        /// video track if present. Multicast — safe to call repeatedly.
        func observeDimensions(of publication: TrackPublication?) {
            guard let videoTrack = publication?.track as? VideoTrack else { return }
            videoTrack.add(delegate: self)
        }

        /// Quick reconnects (ICE restarts, e.g. after a network switch)
        /// leave `connectionState` alone and are only reported here.
        func room(_ room: LiveKit.Room, didStartReconnectWithMode reconnectMode: ReconnectMode) {
            Task { @MainActor [weak viewModel] in
                guard let viewModel, room === viewModel.room, viewModel.state == .connected else { return }
                viewModel.mediaConnectionLost()
                RelayLog.calls.warning(
                    "Call reconnecting mode=\(String(describing: reconnectMode), privacy: .public) room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                )
            }
        }

        func room(_ room: LiveKit.Room, didCompleteReconnectWithMode reconnectMode: ReconnectMode) {
            Task { @MainActor [weak viewModel] in
                guard let viewModel, room === viewModel.room else { return }
                viewModel.mediaConnectionRestored()
            }
        }

        func room(_ room: LiveKit.Room, didUpdateConnectionState connectionState: LiveKit.ConnectionState, from oldValue: LiveKit.ConnectionState) {
            Task { @MainActor [weak viewModel] in
                // Subscription rooms come and go; our publishing room is the call.
                guard let viewModel, room === viewModel.room else { return }
                switch connectionState {
                case .connected:
                    if viewModel.state != .connected {
                        viewModel.state = .connected
                    }
                    viewModel.mediaConnectionRestored()
                case .disconnected:
                    // LiveKit dropping a live call on its own is a failure
                    // to recover from, not a hang-up; our own hang-up and
                    // rejoin disconnect deliberately.
                    if viewModel.state == .connected, !viewModel.isRejoining,
                        viewModel.disconnectTask == nil {
                        viewModel.requestRejoin(reason: "LiveKit disconnected")
                    }
                    viewModel.isReconnecting = false
                    viewModel.isReconnectingVisible = false
                    RelayLog.calls.warning(
                        "LiveKit connection disconnected previous=\(Self.describe(oldValue), privacy: .public) room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                    )
                case .reconnecting:
                    viewModel.mediaConnectionLost()
                    RelayLog.calls.warning(
                        "Call reconnecting room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                    )
                default:
                    break
                }
            }
        }

        /// Fires when the SFU rejects the initial connection (auth, transport,
        /// codec negotiation). Distinct from `didDisconnectWithError`, which
        /// fires after a successful connect terminates.
        func room(_ room: LiveKit.Room, didFailToConnectWithError error: LiveKitError?) {
            let description = error?.localizedDescription ?? "no error reported"
            Task { @MainActor [weak viewModel] in
                guard let viewModel else { return }
                RelayLog.calls.error(
                    "LiveKit connection rejected: \(description, privacy: .private) room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                )
            }
        }

        /// Fires when an already-connected room disconnects, with an optional
        /// error explaining why. A `nil` error indicates a clean local
        /// disconnect; a non-nil error is the most useful signal we get when
        /// a call drops mid-session.
        func room(_ room: LiveKit.Room, didDisconnectWithError error: LiveKitError?) {
            let description = error?.localizedDescription
            Task { @MainActor [weak viewModel] in
                guard let viewModel else { return }
                if let description {
                    RelayLog.calls.error(
                        "LiveKit connection lost: \(description, privacy: .private) room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                    )
                } else {
                    RelayLog.calls.debug(
                        "LiveKit disconnected cleanly room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                    )
                }
            }
        }

        /// Human-readable label for a `LiveKit.ConnectionState` enum value.
        /// Lives on the delegate so the log detail strings stay
        /// stable across LiveKit SDK updates.
        nonisolated private static func describe(_ state: LiveKit.ConnectionState) -> String {
            switch state {
            case .connected: "connected"
            case .disconnected: "disconnected"
            case .reconnecting: "reconnecting"
            case .connecting: "connecting"
            case .disconnecting: "disconnecting"
            }
        }

        /// Human-readable label for a `LiveKit.Track.Kind`. The raw value is
        /// `Int`-backed (`audio=0`, `video=1`, `none=2`) which is useless in
        /// logs.
        nonisolated fileprivate static func describe(_ kind: Track.Kind) -> String {
            switch kind {
            case .audio: "audio"
            case .video: "video"
            case .none: "none"
            default: "unknown(\(kind.rawValue))"
            }
        }

        func room(_ room: LiveKit.Room, participantDidConnect participant: RemoteParticipant) {
            Task { @MainActor [weak viewModel] in
                guard let viewModel else { return }
                let identityStr = participant.identity?.stringValue ?? "(none)"
                let sidStr = participant.sid?.stringValue ?? "(none)"
                let displayName = participant.name ?? "(none)"
                RelayLog.calls.debug(
                    "Remote participant connected identity=\(identityStr, privacy: .private(mask: .hash)) sid=\(sidStr, privacy: .private(mask: .hash)) name=\(displayName, privacy: .private) room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                )
                viewModel.syncParticipants(trackChanged: true)
            }
        }

        func room(_ room: LiveKit.Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
            observeDimensions(of: publication)
            let identityStr = participant.identity?.stringValue ?? "(none)"
            let kind = Self.describe(publication.kind)
            let sid = publication.sid
            Task { @MainActor [weak viewModel] in
                guard let viewModel else { return }
                RelayLog.calls.debug(
                    "Subscribed to remote \(kind, privacy: .public) track identity=\(identityStr, privacy: .private(mask: .hash)) trackSid=\(sid, privacy: .private(mask: .hash)) room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                )
                viewModel.syncParticipants(trackChanged: true)
                if viewModel.isCaptionsEnabled, publication.source == .microphone,
                   let identity = participant.identity?.stringValue,
                   let track = publication.track as? RemoteAudioTrack {
                    await viewModel.attachCaptionTranscriber(to: track, identity: identity, trackSid: sid)
                }
            }
        }

        /// Fires when LiveKit can't subscribe to a remote track — the most
        /// common cause is firewall / NAT blocking the media path while
        /// signalling completes. This is the strongest signal for the
        /// "connected, no media" failure shape.
        func room(_ room: LiveKit.Room, participant: RemoteParticipant, didFailToSubscribeTrackWithSid trackSid: Track.Sid, error: LiveKitError) {
            let identityStr = participant.identity?.stringValue ?? "(none)"
            let description = error.localizedDescription
            Task { @MainActor [weak viewModel] in
                guard let viewModel else { return }
                RelayLog.calls.error(
                    "Failed to subscribe to remote track identity=\(identityStr, privacy: .private(mask: .hash)) trackSid=\(trackSid, privacy: .private(mask: .hash)): \(description, privacy: .private) room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                )
            }
        }

        func room(_ room: LiveKit.Room, participantDidDisconnect participant: RemoteParticipant) {
            Task { @MainActor [weak viewModel] in
                guard let viewModel else { return }
                let identityStr = participant.identity?.stringValue ?? "(none)"
                RelayLog.calls.debug(
                    "Remote participant disconnected identity=\(identityStr, privacy: .private(mask: .hash)) room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                )
                await viewModel.detachCaptionTranscriberIfGone(identity: identityStr)
                viewModel.syncParticipants(trackChanged: true)
            }
        }

        func room(_ room: LiveKit.Room, didUpdateSpeakingParticipants participants: [Participant]) {
            callSignposter.emitEvent("Speaking Update", "speakers=\(participants.count)")
            Task { @MainActor [weak viewModel] in
                // Speaking state is cosmetic — don't bump videoTrackRevision
                // to avoid disrupting the video renderer.
                viewModel?.syncParticipants(trackChanged: false)
            }
        }

        func room(_ room: LiveKit.Room, participant: LocalParticipant, didPublishTrack publication: LocalTrackPublication) {
            observeDimensions(of: publication)
            let kind = Self.describe(publication.kind)
            let sid = publication.sid
            Task { @MainActor [weak viewModel] in
                guard let viewModel else { return }
                RelayLog.calls.debug(
                    "Published local \(kind, privacy: .public) track trackSid=\(sid, privacy: .private(mask: .hash)) room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                )
                // New tracks get new sender cryptors, at key index 0.
                viewModel.applySenderKeyIndex()
                viewModel.videoTrackRevision += 1
            }
        }

        func room(_ room: LiveKit.Room, participant: RemoteParticipant, didPublishTrack publication: RemoteTrackPublication) {
            let identityStr = participant.identity?.stringValue ?? "(none)"
            let kind = Self.describe(publication.kind)
            let sid = publication.sid
            Task { @MainActor [weak viewModel] in
                guard let viewModel else { return }
                RelayLog.calls.debug(
                    "Remote published \(kind, privacy: .public) track identity=\(identityStr, privacy: .private(mask: .hash)) trackSid=\(sid, privacy: .private(mask: .hash)) room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                )
                viewModel.syncParticipants(trackChanged: true)
            }
        }

        /// Per-track LiveKit E2EE state transitions. Only fires when E2EE is
        /// enabled on the room. Normal lifecycle is `.new` → `.ok`. Any other
        /// terminal state (`.missing_key`, `.encryption_failed`,
        /// `.decryption_failed`, `.internal_error`) is the canonical signal
        /// for "connected but no media" on encrypted rooms — surface them
        /// loudly so users on Element-Call interop calls can see the
        /// cryptor failing without having to read os_log.
        func room(_ room: LiveKit.Room, trackPublication: TrackPublication, didUpdateE2EEState state: E2EEState) {
            let stateLabel = state.toString()
            let trackSid = trackPublication.sid
            let trackKind = Self.describe(trackPublication.kind)
            Task { @MainActor [weak viewModel] in
                guard let viewModel else { return }
                switch state {
                case .ok, .new, .key_ratcheted:
                    return
                case .missing_key:
                    RelayLog.calls.warning(
                        "E2EE missing key for \(trackKind, privacy: .public) track trackSid=\(trackSid, privacy: .private(mask: .hash)): remote peer's encryption key hasn't been received yet or was rejected room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                    )
                case .encryption_failed, .decryption_failed, .internal_error:
                    RelayLog.calls.error(
                        "E2EE failure on \(trackKind, privacy: .public) track state=\(stateLabel, privacy: .public) trackSid=\(trackSid, privacy: .private(mask: .hash)) room=\(viewModel.roomID, privacy: .private(mask: .hash))"
                    )
                @unknown default:
                    return
                }
            }
        }

        // First-frame indicator: dimensions become valid here, so bump
        // videoTrackRevision so aspect-ratio observers re-read.
        func room(_ room: LiveKit.Room, participant: RemoteParticipant, trackPublication: RemoteTrackPublication, didUpdateStreamState streamState: StreamState) {
            Task { @MainActor [weak viewModel] in
                viewModel?.videoTrackRevision += 1
            }
        }

        // A peer toggled their camera/mic. We need to refresh the participant
        // snapshot (so `isCameraEnabled` / `isMicrophoneEnabled` flip) AND
        // bump videoTrackRevision so the tile body re-evaluates and
        // `makeVideoView` returns nil for the muted track — which surfaces
        // the placeholder immediately instead of waiting for the next
        // unrelated sync.
        func room(_ room: LiveKit.Room, participant: Participant, trackPublication: TrackPublication, didUpdateIsMuted isMuted: Bool) {
            Task { @MainActor [weak viewModel] in
                viewModel?.syncParticipants(trackChanged: true)
            }
        }

        // Track-removed events behave the same way for our UI: refresh
        // participant state and bump the revision so the placeholder shows.
        func room(_ room: LiveKit.Room, participant: RemoteParticipant, didUnpublishTrack publication: RemoteTrackPublication) {
            Task { @MainActor [weak viewModel] in
                viewModel?.syncParticipants(trackChanged: true)
            }
        }

        func room(_ room: LiveKit.Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
            let sid = publication.sid
            Task { @MainActor [weak viewModel] in
                guard let viewModel else { return }
                if let identity = participant.identity?.stringValue {
                    await viewModel.detachCaptionTranscriber(identity: identity, ifTrackSid: sid)
                }
                viewModel.syncParticipants(trackChanged: true)
            }
        }

        func room(_ room: LiveKit.Room, participant: LocalParticipant, didUnpublishTrack publication: LocalTrackPublication) {
            Task { @MainActor [weak viewModel] in
                viewModel?.videoTrackRevision += 1
            }
        }
    }
}

// MARK: - Errors

/// Errors raised by `CallViewModel.connect`. Only the cases that surface to
/// the user via the error reporter or the call sheet need a
/// `LocalizedError`; internal-only failures can be plain `Swift.Error`.
enum CallViewModelError: LocalizedError {
    case noPublishingConnection
    case missingLocalKey

    var errorDescription: String? {
        switch self {
        case .noPublishingConnection:
            return String(localized: "No call server could be reached for your media. Try again.")
        case .missingLocalKey:
            return String(localized: "The call's encryption key wasn't ready, so media wasn't sent. Try again.")
        }
    }
}
