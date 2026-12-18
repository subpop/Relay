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
import Foundation
import MatrixKit
import MatrixKitCrypto
import MatrixKitSwiftData
import MatrixRTC
import Observation
import OSLog
import RelayShared
import SwiftData
import UserNotifications

private nonisolated let syncSignposter = OSSignposter(
    subsystem: "app.subpop.Relay.performance", category: "SyncStore")

/// The central client coordinator, replacing `MatrixService`.
///
/// ``RelayClient`` owns the MatrixKit `MatrixClient` lifecycle (session
/// restore, login, sync, logout), persists sessions in the keychain,
/// owns the normalized SwiftData store, tracks connectivity, and fans
/// verification-request events out to the UI. Views observe it directly
/// through `@Environment(RelayClient.self)`.
@Observable
final class RelayClient {
    /// The authentication state of the Matrix client.
    enum AuthState: Equatable {
        /// The session state has not yet been determined (app just launched).
        case unknown
        /// No active session; the user needs to sign in.
        case loggedOut
        /// A login attempt is currently in progress.
        case loggingIn
        /// The user is authenticated (associated Matrix user ID).
        case loggedIn(userId: String)
        /// Authentication failed (human-readable error message).
        case error(String)
    }

    /// The synchronization state of the Matrix client.
    enum SyncState: Equatable {
        /// Sync has not been started.
        case idle
        /// The initial sync is in progress.
        case syncing
        /// Sync is running and receiving updates.
        case running
        /// No network connectivity; cached data remains available.
        case offline
        /// Sync encountered an error and stopped.
        case error(String)
    }

    /// Rolling sync statistics for the Activity window.
    ///
    /// Fed by the live delta monitor (`handleSyncDelta`); samples age
    /// out after ten minutes so `rates()` and `buckets()` reflect
    /// recent traffic.
    struct SyncStats {
        /// How long per-delta samples are kept.
        static let sampleRetention: TimeInterval = 600

        /// One sync round-trip's contribution to the rolling window.
        struct Sample {
            var date: Date
            var deltas: Int
            var events: Int
        }

        /// Sync traffic within one minute, for the activity chart.
        struct MinuteBucket {
            /// The minute this bucket starts at, truncated to the minute.
            var start: Date
            var deltas: Int
            var events: Int
        }

        /// When the last live delta arrived.
        var lastSyncAt: Date?
        /// Live deltas seen since session start.
        var totalDeltas = 0
        /// Timeline events carried by those deltas.
        var totalTimelineEvents = 0
        /// To-device messages carried by those deltas.
        var totalToDeviceEvents = 0
        /// Server-reported remaining one-time keys, if ever advertised.
        var lastOneTimeKeyCount: Int?
        /// The most recent sync failure message, if any.
        var lastSyncError: String?
        /// When that failure happened.
        var lastSyncErrorAt: Date?
        /// Per-delta samples for rate computation (pruned to six minutes).
        var samples: [Sample] = []

        /// Record one live delta.
        mutating func record(delta: SyncDelta, at date: Date = Date()) {
            totalDeltas += 1
            let eventCount = delta.joined.values.reduce(0) { $0 + $1.timeline.count }
            totalTimelineEvents += eventCount
            totalToDeviceEvents += delta.toDevice.count
            if let count = delta.signedKeyCount {
                lastOneTimeKeyCount = count
            }
            lastSyncAt = date
            samples.append(Sample(date: date, deltas: 1, events: eventCount))
            let cutoff = date.addingTimeInterval(-Self.sampleRetention)
            samples.removeAll { $0.date < cutoff }
        }

        /// Long-poll syncs return within about 30 s even when idle, so
        /// silence well past that means the connection died.
        static let stallThreshold: TimeInterval = 90

        /// Whether no delta has arrived since the later of the last delta
        /// and `restartedAt` for longer than `stallThreshold`. False
        /// until there is any activity to measure from.
        func isStalled(restartedAt: Date?, now: Date = Date()) -> Bool {
            guard let last = [lastSyncAt, restartedAt].compactMap({ $0 }).max() else {
                return false
            }
            return now.timeIntervalSince(last) > Self.stallThreshold
        }

        /// Record a sync failure.
        mutating func recordError(_ message: String, at date: Date = Date()) {
            lastSyncError = message
            lastSyncErrorAt = date
        }

        /// Deltas and timeline events per minute over the trailing window.
        func rates(window: TimeInterval = 300, now: Date = Date()) -> (
            deltasPerMinute: Double, eventsPerMinute: Double
        ) {
            let cutoff = now.addingTimeInterval(-window)
            let recent = samples.filter { $0.date >= cutoff }
            guard let oldest = recent.map(\.date).min() else { return (0, 0) }
            let minutes = max(now.timeIntervalSince(oldest), 1) / 60
            let deltas = recent.reduce(0) { $0 + $1.deltas }
            let events = recent.reduce(0) { $0 + $1.events }
            return (Double(deltas) / minutes, Double(events) / minutes)
        }

        /// Clear all counters (session teardown).
        mutating func reset() {
            self = SyncStats()
        }

        /// Aggregate samples into per-minute buckets covering the trailing
        /// `minutes` minutes (including empty minutes), oldest first.
        func buckets(minutes: Int = 10, now: Date = Date()) -> [MinuteBucket] {
            guard minutes > 0 else { return [] }
            let minute: TimeInterval = 60
            let reference = now.timeIntervalSinceReferenceDate
            let currentStart = Date(
                timeIntervalSinceReferenceDate: floor(reference / minute) * minute)
            var buckets = (0..<minutes).map { offset in
                MinuteBucket(
                    start: currentStart.addingTimeInterval(
                        -minute * Double(minutes - 1 - offset)),
                    deltas: 0,
                    events: 0)
            }
            let windowStart = buckets[0].start.timeIntervalSinceReferenceDate
            for sample in samples {
                let index = Int(floor(
                    (sample.date.timeIntervalSinceReferenceDate - windowStart) / minute))
                guard buckets.indices.contains(index) else { continue }
                buckets[index].deltas += sample.deltas
                buckets[index].events += sample.events
            }
            return buckets
        }
    }

    /// A notable session moment for the Activity window feed (oldest first).
    struct ActivityEntry: Identifiable {
        let id = UUID()
        let timestamp = Date()
        /// One-line description (e.g. "Initial sync completed").
        let text: String
    }

    /// An incoming session verification request from another device.
    struct IncomingVerification: Identifiable, Equatable {
        /// The flow identifier for the verification request.
        let flowId: String
        /// The device ID that initiated the request.
        let deviceId: String
        /// The Matrix user ID of the sender.
        let senderId: String

        var id: String { flowId }
    }

    /// A room message that passed notification filtering, ready for a
    /// local banner. Produced by the sync-delta monitor.
    struct RoomMessageNotification: Sendable {
        /// The notified event's ID (notification request identifier).
        let eventId: String
        /// The room's ID (thread identifier and tap-navigation payload).
        let roomId: String
        /// The room's display name.
        let roomName: String
        /// The sender's display name, or Matrix ID when no display name is known.
        let authorName: String
        /// The message body.
        let body: String
        /// Whether the message mentions the local user.
        let isMention: Bool
        /// Whether the room is a direct chat.
        let isDirect: Bool
    }

    /// What the verification sheet should show after a successful
    /// self-verification handshake.
    enum SelfVerifyCompletion: Sendable {
        /// Trust is established; the flow is done.
        case verified
        /// Secrets were requested; the user must approve sharing on
        /// the peer device before trust is established.
        case waitingForKeyShare
    }

    /// UserDefaults key for the Labs sliding-sync experiment.
    static let slidingSyncLabsKey = "labs.slidingSync"

    /// UserDefaults key for the "Keep messages" retention setting.
    static let messageRetentionKey = "storage.keepMessages"

    var authState: AuthState = .unknown
    var syncState: SyncState = .idle
    var hasLoadedRooms = false
    var isNetworkConnected = true
    var isSessionVerified = false
    var hasCheckedVerificationState = false
    var pendingVerificationRequest: IncomingVerification?
    /// An accepted incoming verification session awaiting its sheet.
    /// Consumed by the sheet presentation; the handshake continues there.
    var activeVerificationSession: VerificationSession?
    var shouldPresentVerificationSheet = false
    var pendingDeepLink: MatrixURI?
    /// Rolling sync statistics, fed by the live delta monitor.
    var syncStats = SyncStats()
    /// Notable session moments (oldest first, capped), for the Activity window.
    var recentActivity: [ActivityEntry] = []
    /// When the current session was adopted (login or restore). Nil when logged out.
    var sessionStartedAt: Date?
    let errorReporter = ErrorReporter()
    /// Background key-backup restores with progress + cancellation.
    /// Set in `init`, after the observers that capture `self`.
    var keyFetch: KeyFetchCoordinator!

    /// Cached effective notification modes by room ID, refreshed after
    /// sync. Drives mute badges, row sorting, and the dock badge without
    /// per-render network calls.
    var notificationModeCache: [String: MatrixKit.RoomNotificationMode] = [:]

    /// Optimistically hidden room IDs awaiting a left sync delta and index update.
    private var pendingRoomLeaves = PendingRoomLeaves()

    /// Set when the homeserver rejects our access token (`M_UNKNOWN_TOKEN`),
    /// meaning the session was signed out remotely (e.g. from the
    /// homeserver's session management page). Drives the blocking
    /// "Session Signed Out" alert in `ContentView`. Cleared on the next
    /// login or logout.
    var remoteSignOutNoticed = false

    /// Cached highlight keywords from push rules (fed to timelines).
    var notificationKeywords: [String] = []

    /// Joined rooms, including accepted joins not yet present in sync storage,
    /// with pending leaves hidden until their leave sync is stored.
    var rooms: [RelayRoom] {
        let joinedRooms: [RelayRoom]
        if pendingJoinedRooms.isEmpty {
            joinedRooms = cachedRooms
        } else {
            let cachedRoomIds = Set(cachedRooms.map(\.id))
            let pendingOnly = pendingJoinedRooms.values.filter {
                !cachedRoomIds.contains($0.id)
            }
            joinedRooms = Array(pendingOnly) + cachedRooms.map(mergedPendingJoin)
        }
        return joinedRooms.filter { !pendingRoomLeaves.contains($0.id) }
    }

    /// Joined top-level spaces for the space rail.
    var spaces: [RelayRoom] {
        rooms.filter { $0.isSpace && $0.membership == .join && $0.successorRoomId == nil }
    }

    /// Pending invites.
    var invitedRooms: [RelayRoom] {
        cachedInvitedRooms
    }

    /// One page of history fetched after joining a room with a short timeline.
    private nonisolated static let joinedRoomHistoryBackfillLimit = 50
    /// Matches Sliding Sync's default room-list timeline window.
    private nonisolated static let joinedRoomHistoryBackfillThreshold = 10

    static nonisolated func shouldBackfillJoinedRoomHistory(
        eventCount: Int, hasPreviousBatch: Bool
    ) -> Bool {
        hasPreviousBatch && eventCount <= joinedRoomHistoryBackfillThreshold
    }

    /// Whether the Labs sliding-sync experiment is enabled.
    var isSlidingSyncEnabled: Bool {
        UserDefaults.standard.bool(forKey: Self.slidingSyncLabsKey)
    }

    /// Whether the homeserver is known to support simplified sliding
    /// sync. Optimistic when logged out or versions are unknown,
    /// matching `MatrixClient.canUseSlidingSync`.
    var canUseSlidingSync: Bool {
        client?.canUseSlidingSync ?? true
    }

    /// Which loop the live sync is running on.
    private(set) var isUsingSlidingSync = false

    /// Sliding-sync support as the server advertised it. Nil when the
    /// versions fetch never succeeded (e.g. offline at startup).
    var serverSupportsSlidingSync: Bool? {
        guard let client, client.serverVersions != nil else { return nil }
        return client.canUseSlidingSync
    }

    /// Newest spec version advertised by the homeserver (e.g. "v1.15").
    /// Nil when the versions fetch never succeeded.
    var newestServerVersion: String? {
        client?.serverVersions?.versions.max(by: {
            Self.compareSpecVersion($0, $1) == .orderedAscending
        })
    }

    /// Whether the client is actively syncing.
    var isSyncing: Bool {
        syncState == .syncing || syncState == .running
    }

    private var client: MatrixClient?
    @ObservationIgnored private var verificationService: RelayVerificationService?
    @ObservationIgnored private let roomStore = RelayRoomStore()
    @ObservationIgnored private var roomOperations: RelayRoomOperations?
    @ObservationIgnored private var callService: RelayCallService?
    var storeWriter: MatrixStoreWriter? { roomStore.writer }
    var storeReader: MatrixStoreReader? { roomStore.reader }
    /// Rooms whose stored image packs were reconciled with server state this session.
    @ObservationIgnored private var imagePackRefreshedRooms: Set<RoomId> = []
    /// Store-backed room snapshots driving the room list and cached
    /// room presentation. Writer invalidations refresh changed rooms, while
    /// full refreshes cover store attachment and cross-room changes.
    private var cachedRooms: [RelayRoom] = []
    /// Server-accepted joins shown immediately until sync persists them.
    private var pendingJoinedRooms: [String: RelayRoom] = [:]
    /// Joined sync deltas not yet reflected in the room index.
    private var syncJoinedRoomIds: Set<String> = []
    /// Parent-to-children space map driving hierarchy filters (room
    /// list, search) and rail flattening. Built off-main alongside the
    /// room snapshots; read-only on the main actor thereafter.
    var spaceChildIds: [RoomId: Set<RoomId>] = [:]
    /// Pending-invite snapshots, rebuilt alongside `cachedRooms`.
    private var cachedInvitedRooms: [RelayRoom] = []
    /// Explicit joins awaiting their first joined sync timeline.
    @ObservationIgnored private var pendingJoinedRoomHistoryBackfills: Set<String> = []
    /// In-flight one-page history fetches, keyed by room ID.
    @ObservationIgnored private var joinedRoomHistoryBackfillTasks: [String: Task<Void, Never>] = [:]
    var messageSender: MessageSender? { roomStore.messageSender }
    /// Typing state folded from sync ephemeral. Typing revisions wake
    /// indicators without triggering room-index or timeline refreshes.
    private let typingTracker = TypingTracker()
    /// Per-room revision counters, bumped when a persisted room snapshot
    /// changes. Timelines observe their room's entry to refresh.
    var roomRevisions: [String: UInt64] = [:]
    /// Typing revision counters, bumped for rooms with typing-ephemeral
    /// traffic. Observed separately from `roomRevisions` so typing
    /// storms don't trigger full timeline re-renders.
    var typingRevisions: [String: UInt64] = [:]
    /// Per-room revision counters for what call availability depends on:
    /// the room's `m.rtc.slot`, power levels, encryption, the user's
    /// membership, and call memberships. The Call button and the
    /// inspector's Calls setting observe this rather than `roomRevisions`,
    /// so messages and receipts don't re-evaluate calls.
    var callStateRevisions: [String: UInt64] = [:]
    /// Bumped when the homeserver's MatrixRTC support verdict changes.
    var rtcSupportRevision: UInt64 = 0
    /// The call invite ringing the user, if any: the most recent of
    /// ``activeRings``.
    var incomingRing: IncomingRing? { activeRings.values.max { $0.expiresAt < $1.expiresAt } }
    /// Invites ringing the user, by room (MSC4075). Rebuilt for a room when
    /// its call state changes and when its earliest invite expires.
    private(set) var activeRings: [RoomId: IncomingRing] = [:]
    /// Invites the user declined or accepted here, hidden before the echo
    /// of their decline or membership arrives.
    @ObservationIgnored private var declinedRingIds: Set<EventId> = []
    @ObservationIgnored private var ringExpiryTask: Task<Void, Never>?
    /// Invites this client sent, by room: hanging up withdraws them, and
    /// a call nobody answers ends when they're declined or expire.
    @ObservationIgnored private var sentInvites: [RoomId: SentInvite] = [:]
    /// The presence to restore when the Focus that set the user
    /// unavailable ends; non-nil while a Focus is shown on Matrix.
    @ObservationIgnored private var presenceBeforeFocus: UserPresence?
    /// The live call's view model, told when its invite goes unanswered.
    @ObservationIgnored private weak var activeCallViewModel: CallViewModel?

    /// An invite this client sent for a call it started.
    private struct SentInvite {
        var slotId: String
        var eventId: EventId
        var invitees: Set<UserId>
        var expiresAt: Date
        /// Someone answered, or the caller was told nobody would.
        var isSettled = false
        var expiryCheck: Task<Void, Never>?
    }
    /// Secret storage for the session blob and crypto material.
    /// Injected so tests can substitute an ephemeral store: the
    /// default live keychain is shared with the running app, and a
    /// test calling `logout()` would otherwise wipe the real session.
    private let keychain: any KeyStore
    @ObservationIgnored private let sessionPersistence: RelaySessionPersistence
    @ObservationIgnored private let sessionAuthentication: RelaySessionAuthentication
    /// True when the newest session persist failed and still owes the
    /// keychain a write (see `schedulePersistRetry`).
    private var isSessionPersistPending = false
    /// Periodic retry loop for a failed session persist. Deliberately
    /// not cancelled by `stopTasks()`: a pending persist must survive
    /// session-task teardowns and self-terminates once it resolves.
    private var persistRetryTask: Task<Void, Never>?
    @ObservationIgnored private let syncController = RelaySyncController()
    private var notificationTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    /// Watches the room list for the share-extension room cache.
    private var shareCacheWatchTask: Task<Void, Never>?
    /// Debounces share-cache writes during sync bursts.
    private var shareCacheDebounceTask: Task<Void, Never>?
    /// Runs the rolling message-retention trim on a daily cadence.
    private var retentionTask: Task<Void, Never>?
    @ObservationIgnored private let notificationDelivery = RelayNotificationDelivery()
    private var openRoomSubscriptions: Set<RoomId> = []
    /// Pending invites already logged. The server repeats invites in every
    /// sync until resolved; without this each would log once per sync.
    private var loggedInviteRoomIds: Set<String> = []
    /// Left rooms already recorded in the activity feed (same repeat issue).
    private var loggedLeftRoomIds: Set<String> = []
    /// Last full `/members` refresh per room, throttling mention-list
    /// refetches so timeline event bursts don't hammer the server.
    private var fullMembersRefreshAt: [String: Date] = [:]
    @ObservationIgnored private let mediaService = RelayMediaService()
    private let intentDonation = IntentDonationService()
    /// Gates `startSyncIfNeeded` until the adopt flow has attached the
    /// store and run its first sync. The path monitor fires
    /// immediately on install (before restore), and starting the live
    /// loop tokenless forces a wasteful full initial sync that visibly
    /// reconverges every badge. The flow's own `startSyncLoop()` is the
    /// backstop, so skipping early monitor starts loses nothing.
    private var didFinishStartupSync = false
    /// Retained block observers (app lifecycle, protected-data
    /// availability, sync-mode preference changes).
    private var lifecycleObservers: [NSObjectProtocol] = []

    init(
        keychain: any KeyStore = KeychainKeyStore(),
        transportConfiguration: MatrixTransport.Configuration = .init()
    ) {
        self.keychain = keychain
        sessionPersistence = RelaySessionPersistence(keychain: keychain)
        sessionAuthentication = RelaySessionAuthentication(
            keychain: keychain, transportConfiguration: transportConfiguration)
        lifecycleObservers = [
            NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil,
                queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        RelayLog.app.debug("App will terminate")
                        // Best effort: settle any debounced crypto
                        // writes so a quit inside the loss window
                        // cannot drop ratchet state, and land any
                        // session persist still owed to the keychain.
                        _ = Task {
                            await self?.persistSessionAtTermination()
                            await self?.flushCryptoState()
                        }
                    } },
            // The session keychain item is `WhenUnlocked…`: land any
            // pending session persist once protected data (the
            // keychain) becomes available again after a lock.
            NotificationCenter.default.addObserver(
                forName: Notification.Name.NSApplicationProtectedDataDidBecomeAvailable, object: nil,
                queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        _ = Task { await self?.retryPendingSessionPersist() }
                    } },
            // The Labs sliding-sync toggle writes UserDefaults directly;
            // restart the loop when the preference changes mid-session.
            NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil,
                queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.applySyncModePreference() } },
        ]
        // Assigned last: the closures capture `self`, which requires
        // every other stored property to be initialized first.
        keyFetch = KeyFetchCoordinator(
            restore: { [weak self] key, progress in
                guard let self else { throw RelayError.notLoggedIn }
                return try await self.restoreKeyBackup(
                    privateKey: key, progress: progress)
            },
            report: { [weak self] error in
                self?.errorReporter.report(error)
            })
    }

    // MARK: - Session

    /// Restore a previously saved session from the keychain, if any.
    ///
    /// Never runs in Xcode previews: restoring would adopt (and sync)
    /// the user's live account inside the canvas.
    func restoreSession() async {
        guard ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else {
            return
        }
        let generation = sessionPersistence.beginSession()
        let data: Data?
        do {
            data = try await sessionPersistence.load()
        } catch {
            guard sessionPersistence.generation == generation else { return }
            RelayLog.session.error(
                "Saved session unreadable (keychain load failed); staying logged out: \(error.localizedDescription, privacy: .private)")
            authState = .loggedOut
            return
        }
        guard sessionPersistence.generation == generation else { return }
        let restored = await sessionAuthentication.restore(data: data)
        guard sessionPersistence.generation == generation else { return }
        guard let restored else {
            authState = .loggedOut
            return
        }
        let client = restored.client
        await installTokenRefresher(on: client, generation: generation)
        // The stored MXID may differ from the server-assigned one (e.g.
        // unqualified at login time); reconcile before adopting so rooms
        // observe the correct local user. Persist the reconciled ID so the
        // keychain always holds the fully-qualified MXID. A failed whoami
        // (e.g. offline) keeps the stored identity rather than logging out.
        do {
            try await client.reconcileIdentity()
            await persistSessionLoudly(
                for: client, context: "reconcile", generation: generation)
        } catch {
            RelayLog.session.warning(
                "Identity reconciliation failed, using stored user ID: \(error.localizedDescription, privacy: .private)")
        }
        guard sessionPersistence.generation == generation else { return }
        await adopt(client: client, userId: client.userId?.value ?? restored.userId,
                    generation: generation)
    }

    /// Log in with username and password.
    func login(username: String, password: String, homeserver: String) async {
        let generation = sessionPersistence.beginSession()
        authState = .loggingIn
        do {
            let client = try await sessionAuthentication.login(
                username: username, password: password, homeserver: homeserver)
            guard sessionPersistence.generation == generation else { return }
            await installTokenRefresher(on: client, generation: generation)
            guard let userId = client.userId?.value else {
                authState = .error("Sign in succeeded without a user ID.")
                return
            }
            try await sessionPersistence.persist(for: client, generation: generation)
            guard sessionPersistence.generation == generation else { return }
            RelayLog.session.info("Signed in as \(userId, privacy: .private(mask: .hash))")
            await adopt(client: client, userId: userId, generation: generation)
        } catch {
            guard sessionPersistence.generation == generation else { return }
            RelayLog.session.error(
                "Sign-in failed: \(error.localizedDescription, privacy: .private)")
            authState = .error(error.localizedDescription)
        }
    }

    /// Browser-based OIDC login. `openURL` opens the authorization URL
    /// and returns the callback URL (e.g. via `WebAuthenticationSession`).
    func startOAuthLogin(
        homeserver: String,
        openURL: @escaping @Sendable (URL) async throws -> URL
    ) async throws {
        let generation = sessionPersistence.beginSession()
        let client = try await sessionAuthentication.oauthLogin(
            homeserver: homeserver, openURL: openURL)
        guard sessionPersistence.generation == generation else { throw CancellationError() }
        await installTokenRefresher(on: client, generation: generation)
        guard let userId = client.userId?.value else {
            throw RelayError.oauthInvalidURL
        }
        try await sessionPersistence.persist(for: client, generation: generation)
        guard sessionPersistence.generation == generation else { throw CancellationError() }
        await adopt(client: client, userId: userId, generation: generation)
    }

    /// Sign out and clear the saved session.
    ///
    /// UI state flips first so logout feels instant; server invalidation,
    /// the local crypto wipe, and the keychain wipe follow best-effort
    /// (any can stall on a dead network or expired tokens, which must
    /// not trap the UI). Wiping crypto material (cross-signing backup,
    /// device identities, Olm/megolm sessions) means a fresh sign-in
    /// starts unverified, as users expect.
    ///
    /// Destructive: only call from explicit user action (never from
    /// alert dismissal, teardown, or error paths).
    func logout(reason: String = "explicit") async {
        let generation = sessionPersistence.beginSession()
        stopTasks()
        let client = self.client
        let userId = client?.userId
        self.client = nil
        verificationService?.stop()
        verificationService = nil
        roomOperations = nil
        callService?.stop()
        callService = nil
        authState = .loggedOut
        remoteSignOutNoticed = false
        advertisedUploadLimit = nil
        learnedUploadLimit = nil
        syncState = .idle
        hasLoadedRooms = false
        isSessionVerified = false
        hasCheckedVerificationState = false
        pendingVerificationRequest = nil
        activeVerificationSession = nil
        shouldPresentVerificationSheet = false
        notificationDelivery.reset()
        syncStats = SyncStats()
        recentActivity = []
        sessionStartedAt = nil
        notificationModeCache = [:]
        pendingRoomLeaves.reset()
        notificationKeywords = []
        cachedRooms = []
        pendingJoinedRooms = [:]
        syncJoinedRoomIds = []
        cachedInvitedRooms = []
        roomRevisions = [:]
        typingRevisions = [:]
        callStateRevisions = [:]
        activeRings = [:]
        declinedRingIds = []
        ringExpiryTask?.cancel()
        pendingJoinedRoomHistoryBackfills = []
        for task in joinedRoomHistoryBackfillTasks.values {
            task.cancel()
        }
        joinedRoomHistoryBackfillTasks = [:]
        await typingTracker.setLocalUser(nil)
        spaceChildIds = [:]
        roomStore.reset(userId: userId)
        imagePackRefreshedRooms = []
        UserDefaults.standard.removeObject(forKey: "selectedRoomId")
        RelayLog.session.info("Signed out (reason: \(reason, privacy: .public))")
        if let client {
            // Wipe first: `logout()` clears the user ID the wipe needs.
            await client.deleteLocalCryptoMaterial()
            try? await client.logout()
        }
        try? await sessionPersistence.delete(generation: generation)
    }

    /// Clear cached data and resync, staying logged in.
    func clearLocalData() async {
        guard let client, client.userId != nil else { return }
        let generation = sessionPersistence.generation
        syncController.cancelLoop()
        didFinishStartupSync = false
        await stopSDKSync()
        guard sessionPersistence.generation == generation, self.client === client else { return }
        await client.clearDeltaSinks()
        client.setMarkerHealer(nil)
        client.setCiphertextStore(nil)
        await client.setRoomStateProvider(nil)
        guard sessionPersistence.generation == generation, self.client === client else { return }
        await resetStore(for: client)
        guard sessionPersistence.generation == generation, self.client === client else { return }
        await openStore(for: client)
        guard sessionPersistence.generation == generation, self.client === client else { return }
        syncState = .syncing
        do {
            try await initialSyncRoundTrip()
            guard sessionPersistence.generation == generation, self.client === client else { return }
            await scheduleRoomCacheUpdate(.full).value
            guard sessionPersistence.generation == generation, self.client === client else { return }
            syncState = .running
            await refreshNotificationModes()
            guard sessionPersistence.generation == generation, self.client === client else { return }
            didFinishStartupSync = true
            startSyncLoop()
        } catch {
            guard sessionPersistence.generation == generation, self.client === client else { return }
            RelayLog.sync.error(
                "Resync after cache clear failed: \(error.localizedDescription, privacy: .private)")
            if Self.isSessionInvalidation(error) {
                handleRemoteSignOut(softLogout: Self.softLogoutHint(error), source: "cache resync")
            } else {
                syncState = .error(error.localizedDescription)
                syncStats.recordError(error.localizedDescription)
                recordActivity("Resync after cache clear failed")
            }
        }
    }

    /// The current user ID, if logged in.
    func userId() -> String? {
        client?.userId?.value
    }

    // MARK: - Sync

    /// Initial sync round-trip for the active sync mode. The sliding
    /// path passes explicit lists: `slidingSyncOnce` with nil reuses
    /// the engine's stored lists, which are empty before `start`.
    private func initialSyncRoundTrip() async throws {
        guard let client else { return }
        if isSlidingSyncEnabled && client.canUseSlidingSync {
            try await client.slidingSyncOnce(lists: SlidingSyncClient.defaultLists)
        } else {
            try await client.syncOnce(filter: .leanInitial)
        }
    }

    /// Start the background sync loop if it is not already running.
    func startSyncIfNeeded() {
        guard
            client != nil, !syncController.hasLoop, isNetworkConnected,
            didFinishStartupSync
        else { return }
        startSyncLoop()
        if syncState == .idle {
            syncState = .running
        }
    }

    // MARK: - Rooms

    func subscribeToOpenRoom(_ roomId: RoomId) async {
        openRoomSubscriptions.insert(roomId)
        guard syncController.usingSlidingSync, let client else { return }
        await client.slidingSync.subscribe(
            roomId,
            requiredState: SlidingSyncClient.defaultLists["main"]?.requiredState,
            timelineLimit: 50)
    }

    func unsubscribeFromOpenRoom(_ roomId: RoomId) async {
        openRoomSubscriptions.remove(roomId)
        guard syncController.usingSlidingSync, let client else { return }
        await client.slidingSync.unsubscribe(roomId)
    }

    /// Accept a pending invitation.
    @discardableResult
    func acceptInvite(roomId: String) async throws -> RoomId {
        guard let client else { throw MatrixError.notAuthenticated }
        // Spec invitee behavior: an invite carrying `is_direct` auto-marks
        // the room in our own `m.direct`. Best effort so a bookkeeping
        // failure can never reject an accepted invite.
        let directInvite: Bool = {
            guard let invited = invitedRooms.first(where: { $0.roomId.value == roomId }),
                let localUser = invited.localUserId
            else { return false }
            return invited.memberDetails[localUser]?.isDirect == true
        }()
        pendingJoinedRoomHistoryBackfills.insert(roomId)
        do {
            let joinedRoomId = try await client.joinRoom(RoomId(unchecked: roomId))
            if let invited = invitedRooms.first(where: { $0.roomId.value == roomId }) {
                publishPendingJoinedRoom(
                    joinedRoomId, name: invited.name, topic: invited.topic,
                    avatarURL: invited.avatarURL, canonicalAlias: invited.canonicalAlias,
                    isSpace: invited.isSpace)
            } else {
                publishPendingJoinedRoom(joinedRoomId)
            }
            cachedInvitedRooms.removeAll { $0.roomId == joinedRoomId }
            if syncController.usingSlidingSync {
                let requiredState = SlidingSyncClient.defaultLists["main"]?.requiredState
                await client.slidingSync.subscribe(joinedRoomId, requiredState: requiredState)
            }
            if directInvite, let userId = client.userId {
                let accountData = client.accountData
                Task {
                    do {
                        try await accountData.setDirectRoom(
                            joinedRoomId, for: userId, isDirect: true)
                    } catch {
                        RelayLog.messaging.warning(
                            "m.direct auto-mark failed for \(roomId, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
                    }
                }
            }
            return joinedRoomId
        } catch {
            pendingJoinedRoomHistoryBackfills.remove(roomId)
            throw error
        }
    }

    /// Join a room by ID (e.g. an upgrade successor).
    @discardableResult
    func joinRoom(
        roomId: String, name: String? = nil, topic: String? = nil,
        avatarURL: MXCURI? = nil, canonicalAlias: String? = nil,
        isSpace: Bool = false
    ) async throws -> RoomId {
        try await joinRoom(
            idOrAlias: roomId, name: name, topic: topic, avatarURL: avatarURL,
            canonicalAlias: canonicalAlias, isSpace: isSpace)
    }

    /// Decline a pending invitation.
    func declineInvite(roomId: String) async throws {
        guard let client else { return }
        try await client.rooms.leave(RoomId(unchecked: roomId))
    }

    /// Leave a room, hiding it until the corresponding leave is stored by sync.
    func leaveRoom(id: String) async throws {
        guard let client, !pendingRoomLeaves.contains(id) else { return }
        pendingRoomLeaves.begin(id)
        do {
            try await client.rooms.leave(RoomId(unchecked: id))
        } catch {
            if self.client === client {
                pendingRoomLeaves.requestFailed(id)
            }
            throw error
        }
        guard self.client === client else { return }
        pendingJoinedRooms[id] = nil
        syncJoinedRoomIds.remove(id)
        pendingJoinedRoomHistoryBackfills.remove(id)
        joinedRoomHistoryBackfillTasks[id]?.cancel()
        joinedRoomHistoryBackfillTasks[id] = nil
    }

    /// Pin or unpin a room (`m.favourite` tag).
    func setFavourite(roomId: String, isFavourite: Bool) async throws {
        guard let client else { return }
        try await client.accountData.setFavourite(
            RoomId(unchecked: roomId), isFavourite: isFavourite)
        // Sync converges the flag within a round-trip; update the cache
        // immediately so the row moves sections without waiting.
        if let index = cachedRooms.firstIndex(where: { $0.roomId.value == roomId }) {
            cachedRooms[index].isFavourite = isFavourite
        }
    }

    /// Mark a room read up to its latest message. With `sendReceipt` false
    /// (Send Read Receipts off) a private `m.read.private` receipt is sent
    /// instead of the public `m.read` one: invisible to other members, but
    /// it still clears the server's unread count so badges stay cleared
    /// across restarts and other clients agree. `m.fully_read` advances
    /// either way so the unread divider stays correct. Badges additionally
    /// clear locally via the optimistic marker (see
    /// `displayUnreadCount(for:)`), since sync can lag a send by a
    /// round-trip.
    func markAsRead(roomId: String, sendReceipt: Bool = true) async {
        guard let client else { return }
        let matrixRoomId = RoomId(unchecked: roomId)
        // Local echoes (`local:<txn>`) have no server-side event yet, so
        // neither endpoint accepts them — mark up to the newest
        // server-assigned event instead.
        guard let latestEventId = newestMarkableEventId(roomId: matrixRoomId) else { return }
        // Skip when the latest event hasn't advanced since the last mark:
        // layout churn (e.g. window resizes) must not re-post. Re-fire only
        // if a room receipt is now requested that wasn't sent before.
        if !Self.shouldSendMark(
            lastMarked: lastMarkedRead[roomId],
            latestEventId: latestEventId.value,
            sendReceipt: sendReceipt) {
            return
        }
        optimisticReadMarkers[roomId] = latestEventId.value
        clearDeliveredNotifications(forRoomId: roomId)
        await markFullyReadLocally(roomId: matrixRoomId, eventId: latestEventId)

        var receiptSent = false
        var receiptError: String?
        do {
            try await client.roomState.sendReceipt(
                matrixRoomId, eventId: latestEventId,
                receiptType: Self.receiptType(sendReceipt: sendReceipt))
            receiptSent = true
        } catch {
            receiptError = error.localizedDescription
        }
        var fullyReadSent = false
        var fullyReadError: String?
        do {
            try await client.accountData.setFullyRead(matrixRoomId, eventId: latestEventId)
            fullyReadSent = true
        } catch {
            fullyReadError = error.localizedDescription
        }
        let receiptVisibility = sendReceipt ? "public" : "private"
        let receiptStatus = "\(receiptVisibility)-\(receiptSent ? "sent" : "failed")"
        if receiptSent && fullyReadSent {
            RelayLog.timeline.debug(
                "Read state updated room=\(roomId, privacy: .private(mask: .hash)) upTo=\(latestEventId.value, privacy: .private(mask: .hash)) receipt=\(receiptStatus, privacy: .public) fullyRead=sent")
        } else {
            let outcome = receiptSent || fullyReadSent ? "partially updated" : "update failed"
            let receiptError = receiptError ?? "none"
            let fullyReadError = fullyReadError ?? "none"
            RelayLog.timeline.warning(
                "Read state \(outcome, privacy: .public) room=\(roomId, privacy: .private(mask: .hash)) upTo=\(latestEventId.value, privacy: .private(mask: .hash)) receipt=\(receiptStatus, privacy: .public) fullyRead=\(fullyReadSent ? "sent" : "failed", privacy: .public) receiptError=\(receiptError, privacy: .private) fullyReadError=\(fullyReadError, privacy: .private)")
        }
        // Record only on success: a failed mark must stay retryable, or the
        // dedupe above suppresses it until a new message arrives and the
        // room looks stuck unread. `sentReceipt` tracks the *public*
        // receipt only, so flipping Send Read Receipts on re-fires the
        // mark for an event previously cleared privately.
        guard receiptSent || fullyReadSent else { return }
        lastMarkedRead[roomId] = (latestEventId.value, sendReceipt && receiptSent)
    }

    /// Apply the fully-read marker to the local store before its network
    /// update, so unread UI responds immediately.
    func markFullyReadLocally(roomId: RoomId, eventId: EventId) async {
        guard let writer = storeWriter else { return }
        do {
            try await writer.setFullyRead(roomId: roomId, eventId: eventId)
            await scheduleRoomCacheUpdate(.rooms([roomId])).value
            bumpRevision(roomId)
        } catch {
            RelayLog.timeline.warning(
                "Local read marker update failed room=\(roomId.value, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Mark every joined room read up to its latest message. Rooms already
    /// read are cheap no-ops via the `markAsRead` dedupe, and per-room
    /// failures are logged-and-continued there so one room never aborts
    /// the sweep.
    func markAllRoomsAsRead(
        sendReceipt: Bool = UserDefaults.standard.object(forKey: "safety.sendReadReceipts") as? Bool ?? true
    ) async {
        for room in rooms {
            await markAsRead(roomId: room.roomId.value, sendReceipt: sendReceipt)
        }
    }

    /// The receipt type for a mark-as-read: public when the user shares
    /// read state, private (same-account, invisible to others) otherwise.
    /// Pure so the selection stays unit-tested.
    static nonisolated func receiptType(sendReceipt: Bool) -> String {
        sendReceipt ? "m.read" : "m.read.private"
    }

    /// Whether a mark-as-read send should fire for `latestEventId`, given
    /// the last successful mark and whether a room receipt is requested.
    /// Pure so the retry/dedupe contract stays unit-tested.
    static nonisolated func shouldSendMark(
        lastMarked: (eventId: String, sentReceipt: Bool)?,
        latestEventId: String,
        sendReceipt: Bool
    ) -> Bool {
        guard let lastMarked else { return true }
        guard lastMarked.eventId == latestEventId else { return true }
        // Same event: re-fire only if a receipt is now requested that
        // wasn't actually sent before (e.g. the earlier receipt failed but
        // fully-read succeeded, or the setting was flipped on).
        return sendReceipt && !lastMarked.sentReceipt
    }

    /// Newest event ID safe to send receipts for, skipping local echoes
    /// (`local:<txn>`), which the receipt/read-marker endpoints reject.
    static nonisolated func newestMarkableEventId(in eventIds: [String]) -> String? {
        eventIds.last(where: isMarkableEventId)
    }

    /// Whether an event ID is safe to send receipts for (i.e. not a local
    /// echo awaiting server confirmation).
    static nonisolated func isMarkableEventId(_ eventId: String) -> Bool {
        !eventId.hasPrefix("local:")
    }

    /// Unread count for display: zero when the room's newest server event
    /// is one this client already marked read (the synced server count may
    /// still be stale). Falls back to the server count when a newer event
    /// arrived or nothing was marked yet.
    func displayUnreadCount(for room: RelayRoom) -> Int {
        isOptimisticallyRead(room) ? 0 : room.unreadCount
    }

    /// Highlight count for display, with the same optimistic clear as
    /// `displayUnreadCount(for:)`.
    func displayHighlightCount(for room: RelayRoom) -> Int {
        isOptimisticallyRead(room) ? 0 : room.highlightCount
    }

    /// Whether the room's newest server-assigned event was already marked
    /// read by this client. A pending own echo neither defeats the clear
    /// nor hides genuine unread state: only server-assigned IDs count.
    private func isOptimisticallyRead(_ room: RelayRoom) -> Bool {
        guard let marker = optimisticReadMarkers[room.roomId.value],
              let newest = room.newestEventId,
              Self.isMarkableEventId(newest) else {
            return false
        }
        return newest == marker
    }

    /// The room's newest markable (server-assigned) event ID, if any.
    /// Local echoes (`local:<txn>`) are skipped: the receipt/read-marker
    /// endpoints reject them.
    private func newestMarkableEventId(roomId: RoomId) -> EventId? {
        guard let newest = storedRoom(roomId)?.newestEventId,
              Self.isMarkableEventId(newest)
        else {
            // The cache may not know this room yet (e.g. mid-sync); fall
            // back to a bounded store read.
            let ids = ((try? storeReader?.timeline(roomId, limit: 5)) ?? []).map(\.eventId.value)
            return Self.newestMarkableEventId(in: ids).map { EventId(unchecked: $0) }
        }
        return EventId(unchecked: newest)
    }

    /// Remove this room's delivered message banners now that it reads as
    /// read. Best-effort: notification removal never fails a mark.
    private func clearDeliveredNotifications(forRoomId roomId: String) {
        let center = UNUserNotificationCenter.current()
        Task {
            let identifiers = await center.deliveredNotifications()
                .filter { $0.request.content.userInfo["roomId"] as? String == roomId }
                .map(\.request.identifier)
            guard !identifiers.isEmpty else { return }
            center.removeDeliveredNotifications(withIdentifiers: identifiers)
        }
    }

    /// Download media bytes: memory callers go through the disk cache
    /// first, so pruned server media still resolves when previously
    /// fetched. Returns nil on failure (logged once per MXC).
    func downloadMedia(mxcURL: String) async -> Data? {
        await mediaService.downloadMedia(mxcURL: mxcURL, client: client)
    }

    /// Download and decrypt an encrypted file, or nil on failure. Only the
    /// encrypted bytes are cached; decryption happens on every call.
    func downloadDecryptedMedia(file: EncryptedFile) async -> Data? {
        await mediaService.downloadDecryptedMedia(file: file, client: client)
    }

    /// Newest event ID already marked read per room (plus whether the
    /// *public* room receipt was sent), so repeat triggers without new
    /// messages post nothing. Recorded only on success so failed marks
    /// stay retryable.
    private var lastMarkedRead: [String: (eventId: String, sentReceipt: Bool)] = [:]

    /// Newest event ID successfully marked read per room. Sync can lag a
    /// read send by a round-trip, so display sites clear badges locally
    /// until a newer event arrives.
    private var optimisticReadMarkers: [String: String] = [:]

    /// Download the full bytes for a timeline attachment, decrypting when
    /// the event carries an encrypted file reference.
    func mediaBytes(_ download: MediaFileHelper.Download) async -> Data? {
        await mediaService.mediaBytes(download, client: client)
    }

    /// Download a thumbnail for a timeline attachment. Prefers the
    /// server-generated thumbnail (decrypting it when the metadata carries
    /// an encrypted thumbnail reference), falling back to a
    /// server-side-scaled thumbnail of the full content, and finally to
    /// the full decrypted bytes (which the caller downscales by display).
    /// The last fallback is what makes encrypted attachments without a
    /// separate encrypted thumbnail render at all.
    func mediaThumbnail(
        _ download: MediaFileHelper.Download, width: UInt64, height: UInt64
    ) async -> Data? {
        await mediaService.mediaThumbnail(download, width: width, height: height, client: client)
    }

    /// Make a timeline view model for a room, or nil when unknown.
    func makeTimelineViewModel(roomId: String) -> TimelineViewModel? {
        guard storedRoom(RoomId(unchecked: roomId)) != nil else { return nil }
        return TimelineViewModel(
            roomId: roomId,
            client: self,
            highlights: notificationKeywords,
            errorReporter: errorReporter)
    }

    /// Download (and cache) an avatar thumbnail, falling back to the
    /// full image when the server has no thumbnail for the MXC.
    func avatarThumbnail(mxcURL: String, size: CGFloat) async -> NSImage? {
        await mediaService.avatarThumbnail(mxcURL: mxcURL, size: size, client: client)
    }

    /// Effective notification mode for a room (override or type default).
    func effectiveNotificationMode(for room: RelayRoom) async -> MatrixKit.RoomNotificationMode {
        if let cached = notificationModeCache[room.roomId.value] {
            return cached
        }
        guard let client else { return .mentionsAndKeywordsOnly }
        if let override = try? await client.notifications.getRoomNotificationMode(
            roomId: room.roomId)
        {
            notificationModeCache[room.roomId.value] = override
            return override
        }
        let isOneToOne = room.presentsAsDirect
        guard
            let mode = try? await client.notifications.getDefaultNotificationMode(
                isOneToOne: isOneToOne)
        else {
            return isOneToOne ? .allMessages : .mentionsAndKeywordsOnly
        }
        let mapped: MatrixKit.RoomNotificationMode
        switch mode {
        case .allMessages: mapped = .allMessages
        case .mentionsAndKeywordsOnly: mapped = .mentionsAndKeywordsOnly
        case .mute: mapped = .mute
        }
        notificationModeCache[room.roomId.value] = mapped
        return mapped
    }

    /// Whether a room is muted (cached mode).
    func isMuted(roomId: String) -> Bool {
        notificationModeCache[roomId] == .mute
    }

    /// The cached per-room notification mode, if an override is known.
    func notificationMode(roomId: String) -> RoomNotificationMode? {
        notificationModeCache[roomId]
    }

    /// Refresh notification modes (defaults plus per-room overrides)
    /// and highlight keywords from a single push-rules fetch.
    func refreshNotificationModes() async {
        guard let client else { return }
        let snapshot: NotificationModeSnapshot?
        do {
            snapshot = try await client.notifications.notificationModeSnapshot()
        } catch {
            RelayLog.app.warning(
                "Push-rules fetch failed; falling back to defaults: \(error.localizedDescription, privacy: .private)")
            snapshot = nil
        }
        notificationKeywords = snapshot?.keywords ?? []
        for room in rooms {
            let isOneToOne = room.presentsAsDirect
            notificationModeCache[room.roomId.value] =
                snapshot?.mode(for: room.roomId, isOneToOne: isOneToOne)
                ?? (isOneToOne ? .allMessages : .mentionsAndKeywordsOnly)
        }
    }

    private func effectiveDefault(for room: RelayRoom) async -> MatrixKit.RoomNotificationMode {
        guard let client else { return .mentionsAndKeywordsOnly }
        let isOneToOne = room.presentsAsDirect
        guard
            let mode = try? await client.notifications.getDefaultNotificationMode(
                isOneToOne: isOneToOne)
        else {
            return isOneToOne ? .allMessages : .mentionsAndKeywordsOnly
        }
        switch mode {
        case .allMessages: return .allMessages
        case .mentionsAndKeywordsOnly: return .mentionsAndKeywordsOnly
        case .mute: return .mute
        }
    }

    // MARK: - Verification

    /// Refresh cross-signing verification state.
    func refreshVerificationState() async {
        guard let verificationService else { return }
        let state = await verificationService.refreshState()
        guard self.verificationService === verificationService else { return }
        isSessionVerified = state.verified
        hasCheckedVerificationState = state.checked
    }

    /// Key backup and account recovery status.
    func encryptionStatus() async -> EncryptionStatus {
        guard let verificationService else { return EncryptionStatus() }
        return await verificationService.encryptionStatus()
    }

    /// Verified/unverified counts for this account's other sessions.
    /// Nil when logged out or the key query fails.
    func otherDeviceVerificationCounts() async -> (verified: Int, unverified: Int)? {
        guard let verificationService else { return nil }
        return await verificationService.otherDeviceVerificationCounts()
    }

    /// Account capabilities advertised by the server. Nil when logged out
    /// or the fetch fails.
    func serverCapabilities() async -> ServerCapabilities? {
        guard let client else { return nil }
        return try? await client.auth.capabilities()
    }

    /// The largest upload the server is known to accept, in bytes: the
    /// smaller of the limit it advertises and the limit learned from a
    /// rejected upload (e.g. a proxy's cap the server doesn't advertise).
    /// Nil when neither is known.
    var uploadSizeLimit: Int? {
        [advertisedUploadLimit, learnedUploadLimit].compactMap(\.self).min()
    }

    private var advertisedUploadLimit: Int?
    private var learnedUploadLimit: Int?

    /// Fetches the upload limit the server advertises (`m.upload.size`).
    func refreshUploadSizeLimit() async {
        guard let client else { return }
        do {
            advertisedUploadLimit = try await client.media.config().uploadSize
        } catch {
            RelayLog.media.warning(
                "Media config lookup failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Records that an upload of `size` bytes was rejected as too large, so
    /// files at least that big are flagged before they're sent.
    func noteUploadTooLarge(size: Int) {
        learnedUploadLimit = min(learnedUploadLimit ?? .max, size - 1)
    }

    /// Decline the pending incoming verification request.
    func declinePendingVerificationRequest() async {
        guard let request = pendingVerificationRequest else { return }
        await declineVerificationRequest(request)
    }

    /// Decline an incoming verification request.
    func declineVerificationRequest(_ request: IncomingVerification) async {
        if pendingVerificationRequest == request {
            pendingVerificationRequest = nil
        }
        await verificationService?.declineRequest(request)
    }

    /// The shared verification monitor, for driving SAS flows.
    func verificationMonitor() async -> VerificationMonitor? {
        verificationService?.monitor
    }

    /// Start verifying a peer device (requester role).
    func requestVerification(userId: String, deviceId: String?) async throws -> VerificationSession {
        guard let verificationService else { throw RelayError.notLoggedIn }
        return try await verificationService.requestVerification(userId: userId, deviceId: deviceId)
    }

    /// Accept the pending incoming verification request (responder role).
    /// Stores the live session for the sheet and presents it. On failure
    /// the request stays pending so the user can retry or decline.
    func acceptPendingVerificationRequest() async {
        guard let request = pendingVerificationRequest else { return }
        do {
            activeVerificationSession = try await acceptVerificationRequest(request)
            shouldPresentVerificationSheet = true
        } catch {
            RelayLog.session.error(
                "Verification accept failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Accept an incoming verification request (responder role).
    func acceptVerificationRequest(
        _ request: IncomingVerification
    ) async throws -> VerificationSession {
        guard let verificationService else { throw RelayError.notLoggedIn }
        let session = try await verificationService.acceptRequest(request)
        pendingVerificationRequest = nil
        return session
    }

    /// MAC our keys after the user approves an SAS match: this device's
    /// ed25519 key plus the cross-signing master key when available. The
    /// monitor drives the rest of the flow (done) itself.
    func confirmVerification(_ session: VerificationSession) async throws {
        guard let verificationService else { throw RelayError.notLoggedIn }
        try await verificationService.confirm(session)
    }

    /// Post-SAS trust step for a completed self-verification (mirrors mx
    /// `postVerify`). With local cross-signing keys, sign the peer
    /// device; otherwise request the private halves from it — approving
    /// on the peer delivers them via `m.secret.send`, which heals
    /// verification state on arrival. Returns nil when the peer is not
    /// our own device (no trust step applies).
    func completeSelfVerification(
        _ session: VerificationSession
    ) async throws -> SelfVerifyCompletion? {
        guard let verificationService else { throw RelayError.notLoggedIn }
        return try await verificationService.completeSelfVerification(session)
    }

    /// Recover 4S secrets with an `Es...` recovery key: unlocks secret
    /// storage and imports the cross-signing private keys. Returns the
    /// outcome, whose backup key feeds the separate `restoreKeyBackup`
    /// step.
    func recover(
        withRecoveryKey key: String,
        progress: (@Sendable (KeyFetchProgress) async -> Void)? = nil
    ) async throws -> RecoveryOutcome {
        guard let verificationService else { throw RelayError.notLoggedIn }
        return try await verificationService.recover(withRecoveryKey: key, progress: progress)
    }

    /// Recover 4S secrets with the account passphrase. CPU-heavy by
    /// design (PBKDF2 key derivation); prefer a detached task.
    func recover(
        withPassphrase passphrase: String,
        progress: (@Sendable (KeyFetchProgress) async -> Void)? = nil
    ) async throws -> RecoveryOutcome {
        guard let verificationService else { throw RelayError.notLoggedIn }
        return try await verificationService.recover(withPassphrase: passphrase, progress: progress)
    }

    /// Download and import every backed-up megolm session. Separate
    /// from recovery — restores are large and belong behind their own
    /// progress UI. Returns the number of sessions imported.
    func restoreKeyBackup(
        privateKey: Data,
        progress: (@Sendable (KeyFetchProgress) async -> Void)? = nil
    ) async throws -> Int {
        guard let verificationService else { throw RelayError.notLoggedIn }
        return try await verificationService.restoreKeyBackup(privateKey: privateKey, progress: progress)
    }

    /// Fires when incoming secret halves finish the set.
    func secretShareEvents() async -> AsyncStream<SecretShareEvent>? {
        guard let verificationService else { return nil }
        return await verificationService.secretShareEvents()
    }

    /// Ask a verified peer device for the key-backup private key
    /// (post-verification restore offer). The answer arrives through
    /// `secretShareEvents()` as `SecretShareEvent.backupKeyReceived`.
    /// Pass nil to ask all devices. Only peers holding the key answer.
    @discardableResult
    func requestBackupKey(from deviceId: String?) async throws -> String {
        guard let verificationService else { throw RelayError.notLoggedIn }
        return try await verificationService.requestBackupKey(from: deviceId)
    }

    /// This device's standing with the account's key backup, or nil when
    /// logged out or the server cannot be reached.
    func keyBackupStatus() async -> KeyBackupStatus? {
        guard let verificationService else { return nil }
        return await verificationService.keyBackupStatus()
    }

    /// Create the account's first key backup, with the recovery key to
    /// show the user. Throws when the account already has a backup.
    func setUpKeyBackup() async throws -> NewKeyBackup {
        guard let verificationService else { throw RelayError.notLoggedIn }
        return try await verificationService.setUpKeyBackup()
    }

    /// Upload every pending message key to the key backup now. Reports a
    /// failure to the user and returns nil; otherwise returns the
    /// resulting status.
    func backUpKeysNow() async -> KeyBackupStatus? {
        guard let verificationService else { return nil }
        do {
            return try await verificationService.backUpKeysNow()
        } catch {
            errorReporter.report(.keyBackupUploadFailed(error.localizedDescription))
            return nil
        }
    }

    /// The key-backup key held on this device, when it belongs to the
    /// account's current backup. A key left over from a backup that was
    /// since replaced decrypts nothing, so it reads as absent.
    func storedBackupKey() async -> Data? {
        await verificationService?.storedBackupKey()
    }

    /// Restore the key backup in the background via ``keyFetch``, with
    /// the key held on this device or, failing that, one asked of every
    /// peer device. Used by Settings; the verification sheet hands keys
    /// it already holds to the coordinator directly.
    func startBackupRestore() {
        guard !keyFetch.isRestoring else { return }
        Task { [weak self] in
            guard let self else { return }
            guard let verificationService else {
                errorReporter.report(.keyBackupRestoreFailed(
                    "Key backup is not enabled for this account."))
                return
            }
            let result = await verificationService.backupKeyForRestore()
            guard self.verificationService === verificationService else { return }
            switch result {
            case .backupDisabled:
                errorReporter.report(.keyBackupRestoreFailed(
                    "Key backup is not enabled for this account."))
            case .unavailable:
                errorReporter.report(.keyBackupRestoreFailed(
                    "No device answered the backup key request."))
            case .available(let key):
                keyFetch.startBackupRestore(
                    title: "Restoring message history", backupKey: key)
            }
        }
    }

    /// Build a verification sheet model for an outgoing flow.
    func makeSessionVerificationViewModel() -> SessionVerificationViewModel {
        SessionVerificationViewModel(client: self)
    }

    // MARK: - Devices

    /// All known sessions, current device first by sort order upstream.
    func devices() async throws -> [DeviceInfo] {
        guard let client else { return [] }
        return try await client.auth.devices()
    }

    /// This session's device ID.
    func deviceId() async -> String? {
        await client?.session.deviceId.value
    }

    // MARK: - Account

    /// The homeserver URL this session is connected to.
    func homeserver() -> URL? {
        client?.homeserver
    }

    /// The local server name (`host[:port]`) for `via` fields on space
    /// membership events.
    private var localServerName: String? {
        guard let url = homeserver(), let host = url.host(), !host.isEmpty else {
            return nil
        }
        if let port = url.port {
            return "\(host):\(port)"
        }
        return host
    }

    /// The current user's display name, if set.
    func userDisplayName() async -> String? {
        guard let client, let userId = client.userId else { return nil }
        return try? await client.profile.getDisplayName(userId)
    }

    /// The current user's avatar MXC URL, if set.
    func userAvatarURL() async -> String? {
        guard let client, let userId = client.userId else { return nil }
        return try? await client.profile.getAvatarURL(userId)?.value
    }

    /// Set the current user's display name.
    func setDisplayName(_ name: String) async throws {
        guard let client, let userId = client.userId else { return }
        try await client.profile.setDisplayName(userId, name: name)
    }

    /// Upload an avatar image and set it as the current user's avatar.
    /// Returns the MXC URL.
    @discardableResult
    func uploadUserAvatar(mimeType: String, data: Data) async throws -> String {
        guard let client, let userId = client.userId else {
            throw RelayError.notLoggedIn
        }
        let mxc = try await client.media.upload(data, mimeType: mimeType)
        try await client.profile.setAvatarURL(userId, url: mxc)
        return mxc.value
    }

    /// Clear the current user's avatar.
    func removeUserAvatar() async throws {
        guard let client, let userId = client.userId else { return }
        let _: EmptyResponse = try await client.transport.send(
            .put,
            path: "/_matrix/client/v3/profile/\(userId.value)/avatar_url",
            body: AvatarURLResponse(),
            accessToken: await client.session.accessToken)
    }

    // MARK: - Notifications

    /// Default notification mode for direct (or group) rooms.
    func getDefaultNotificationMode(isOneToOne: Bool) async throws -> DefaultNotificationMode {
        guard let client else { throw RelayError.notLoggedIn }
        return try await client.notifications.getDefaultNotificationMode(
            isOneToOne: isOneToOne)
    }

    /// Set the default notification mode for direct (or group) rooms.
    func setDefaultNotificationMode(isOneToOne: Bool, mode: DefaultNotificationMode) async throws {
        guard let client else { throw RelayError.notLoggedIn }
        try await client.notifications.setDefaultNotificationMode(
            isOneToOne: isOneToOne, mode: mode)
    }

    /// Notification keywords (also drive timeline highlights).
    func getNotificationKeywords() async throws -> [String] {
        guard let client else { return [] }
        return try await client.notifications.getNotificationKeywords()
    }

    /// Add a notification keyword.
    func addNotificationKeyword(_ keyword: String) async throws {
        guard let client else { return }
        try await client.notifications.addNotificationKeyword(keyword)
    }

    /// Remove a notification keyword.
    func removeNotificationKeyword(_ keyword: String) async throws {
        guard let client else { return }
        try await client.notifications.removeNotificationKeyword(keyword)
    }

    /// Whether call notifications are enabled.
    func isCallNotificationEnabled() async throws -> Bool {
        guard let client else { return false }
        return try await client.notifications.isCallNotificationEnabled()
    }

    /// Set whether call notifications are enabled.
    func setCallNotificationEnabled(_ enabled: Bool) async throws {
        guard let client else { return }
        try await client.notifications.setCallNotificationEnabled(enabled)
    }

    /// Whether invite notifications are enabled.
    func isInviteNotificationEnabled() async throws -> Bool {
        guard let client else { return true }
        return try await client.notifications.isInviteNotificationEnabled()
    }

    /// Set whether invite notifications are enabled.
    func setInviteNotificationEnabled(_ enabled: Bool) async throws {
        guard let client else { return }
        try await client.notifications.setInviteNotificationEnabled(enabled)
    }

    /// Whether whole-room mentions notify.
    func isRoomMentionEnabled() async throws -> Bool {
        guard let client else { return true }
        return try await client.notifications.isRoomMentionEnabled()
    }

    /// Set whether whole-room mentions notify.
    func setRoomMentionEnabled(_ enabled: Bool) async throws {
        guard let client else { return }
        try await client.notifications.setRoomMentionEnabled(enabled)
    }

    /// Whether direct user mentions notify.
    func isUserMentionEnabled() async throws -> Bool {
        guard let client else { return true }
        return try await client.notifications.isUserMentionEnabled()
    }

    /// Set whether direct user mentions notify.
    func setUserMentionEnabled(_ enabled: Bool) async throws {
        guard let client else { return }
        try await client.notifications.setUserMentionEnabled(enabled)
    }

    /// Whether encrypted/unencrypted notification settings are consistent.
    func hasConsistentNotificationSettings() async throws -> Bool {
        guard let client else { return true }
        return try await client.notifications.hasConsistentNotificationSettings()
    }

    /// Repair inconsistent encrypted/unencrypted notification settings.
    func fixInconsistentNotificationSettings() async throws {
        guard let client else { return }
        try await client.notifications.fixInconsistentNotificationSettings()
    }

    /// Room IDs with per-room notification overrides.
    func roomsWithCustomNotificationSettings() async throws -> [String] {
        guard let client else { return [] }
        return try await client.notifications.roomsWithCustomNotificationSettings().map(\.value)
    }

    /// Per-room notification mode override, if any.
    func roomNotificationMode(roomId: String) async throws -> RoomNotificationMode? {
        guard let client else { return nil }
        return try await client.notifications.getRoomNotificationMode(
            roomId: RoomId(unchecked: roomId))
    }

    /// Set a per-room notification mode override.
    func setRoomNotificationMode(roomId: String, mode: RoomNotificationMode) async throws {
        guard let client else { return }
        try await client.notifications.setRoomNotificationMode(
            roomId: RoomId(unchecked: roomId), mode: mode)
        notificationModeCache[roomId] = mode
    }

    /// Clear a per-room notification mode override.
    func restoreDefaultRoomNotificationMode(roomId: String) async throws {
        guard let client else { return }
        try await client.notifications.restoreDefaultRoomNotificationMode(
            roomId: RoomId(unchecked: roomId))
        notificationModeCache.removeValue(forKey: roomId)
        if let room = rooms.first(where: { $0.roomId.value == roomId }) {
            notificationModeCache[roomId] = await effectiveDefault(for: room)
        }
    }

    // MARK: - Calls

    /// Enable calls in `roomId` (see `RelayCallService.openCallSlot`).
    func openCallSlot(roomId: String) async throws {
        guard let callService else { throw RelayError.notLoggedIn }
        let matrixRoomId = RoomId(unchecked: roomId)
        try await callService.openCallSlot(
            roomId: matrixRoomId,
            roomIsEncrypted: storedRoom(matrixRoomId)?.isEncrypted ?? false)
        // Wake views that read the slot (Call button, inspector) now.
        bumpRevision(matrixRoomId)
        bumpCallState(matrixRoomId)
    }

    /// Turn calls off in `roomId` (see `RelayCallService.closeCallSlot`).
    func closeCallSlot(roomId: String) async throws {
        guard let callService else { throw RelayError.notLoggedIn }
        let matrixRoomId = RoomId(unchecked: roomId)
        try await callService.closeCallSlot(
            roomId: matrixRoomId,
            roomIsEncrypted: storedRoom(matrixRoomId)?.isEncrypted ?? false)
        // Wake views that read the slot (Call button, inspector) now.
        bumpRevision(matrixRoomId)
        bumpCallState(matrixRoomId)
    }

    /// Whether calls are on in `roomId` and whether the local user may
    /// turn them on or off (see `RelayCallService.callSetting`).
    func callSetting(roomId: String) async -> CallSetting? {
        await callService?.callSetting(roomId: RoomId(unchecked: roomId), reader: storeReader)
    }

    /// Whether a call can be started or joined in `roomId`, and why not
    /// (see `RelayCallService.callAvailability`).
    func callAvailability(roomId: String) async -> RTCCallAvailability {
        guard let callService else { return .serverUnsupported }
        let matrixRoomId = RoomId(unchecked: roomId)
        return await callService.callAvailability(
            roomId: matrixRoomId, reader: storeReader,
            roomIsEncrypted: storedRoom(matrixRoomId)?.isEncrypted ?? false)
    }

    /// Who is already in `roomId`'s call, as the Call button's join
    /// choice (see `RelayCallService.callJoinChoice`).
    func callJoinChoice(roomId: String) async -> CallJoinChoice {
        guard let callService else { return CallJoinChoice(memberIntents: []) }
        let matrixRoomId = RoomId(unchecked: roomId)
        return await callService.callJoinChoice(
            roomId: matrixRoomId,
            roomIsEncrypted: storedRoom(matrixRoomId)?.isEncrypted ?? false)
    }

    // MARK: - Focus Status

    /// Whether a Focus with Relay's filter is on and silences incoming
    /// calls: they don't ring, and only a notification records them.
    private(set) var callsSilencedByFocus = false

    /// Apply Relay's Focus filter (`RelayFocusFilter`): run by the system
    /// when a Focus with it turns on or off, and at launch.
    func applyFocusFilter(silencesCalls: Bool, showsUnavailable: Bool, statusMessage: String?) async {
        RelayLog.calls.info(
            "Focus filter applied silencesCalls=\(silencesCalls, privacy: .public) showsUnavailable=\(showsUnavailable, privacy: .public)")
        callsSilencedByFocus = silencesCalls
        await applyFocusPresence(isFocused: showsUnavailable, statusMessage: statusMessage)
    }

    /// The setting that allows sharing Focus status on Matrix. Off unless
    /// the user turns it on in Settings.
    nonisolated static let shareFocusStatusKey = "safety.shareFocusStatus"

    /// Show the user as unavailable on Matrix while a Focus with Relay's
    /// filter is on (`RelayFocusFilter`), and restore their presence when it
    /// ends. Does nothing unless sharing Focus status is on.
    func applyFocusPresence(isFocused: Bool, statusMessage: String?) async {
        guard isFocused, UserDefaults.standard.bool(forKey: Self.shareFocusStatusKey) else {
            await endFocusPresence()
            return
        }
        guard let client, let userId = client.userId else { return }
        do {
            if presenceBeforeFocus == nil {
                presenceBeforeFocus = (try? await client.profile.presence(userId))
                    ?? UserPresence(presence: .online)
            }
            let message = statusMessage.flatMap { $0.isEmpty ? nil : $0 }
            try await client.profile.setPresence(userId, presence: .unavailable, statusMessage: message)
            // Syncing would otherwise mark the user online again.
            await client.sync.setPresence(.unavailable)
            RelayLog.calls.info("Focus shown on Matrix: unavailable")
        } catch {
            RelayLog.calls.error("Focus presence failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Restore the presence a Focus replaced, e.g. when the Focus ends or
    /// sharing Focus status is turned off.
    func endFocusPresence() async {
        guard let client, let userId = client.userId, let previous = presenceBeforeFocus else { return }
        presenceBeforeFocus = nil
        await client.sync.setPresence(nil)
        do {
            try await client.profile.setPresence(
                userId, presence: previous.presence == .unavailable ? .online : previous.presence,
                statusMessage: previous.statusMessage)
            RelayLog.calls.info("Focus presence restored")
        } catch {
            RelayLog.calls.error("Focus presence restore failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Ringing

    /// Rebuild the ringing invites for `roomIds` from the store, then
    /// schedule the next re-check at the earliest expiry.
    func refreshRings(in roomIds: [RoomId]) async {
        guard let callService else { return }
        // Only ring for calls this homeserver can join.
        let supported = await callService.isServerSupported()
        let now = Date.now
        for roomId in Set(roomIds) {
            activeRings[roomId] = supported
                ? storedRoom(roomId).flatMap {
                    callService.incomingRing(in: $0, excluding: declinedRingIds, now: now)
                }
                : nil
            if sentInvites[roomId] != nil, let reader = storeReader {
                await settleSentInvite(in: roomId, reader: reader, now: now)
            }
        }
        scheduleRingExpiry()
    }

    /// End the caller's call when everyone rung declined, or the invite
    /// expired with none of them joined; stop checking once one joins.
    private func settleSentInvite(in roomId: RoomId, reader: MatrixStoreReader, now: Date) async {
        guard var sent = sentInvites[roomId], !sent.isSettled else { return }
        let members = (try? reader.stickyMap(
            roomId: roomId, type: RTCIdentifier.memberEventType, now: now)) ?? []
        let answered = members.contains { entry in
            guard sent.invitees.contains(entry.key.sender),
                  let member = RTCMember(content: entry.event.content)
            else { return false }
            return member.membership == .join && member.slotId == sent.slotId
        }
        let declines = (try? reader.stickyMap(
            roomId: roomId, type: RTCRinging.declineEventType, now: now)) ?? []
        let declinedBy = Set(declines.compactMap { entry in
            RTCDecline.declinedInvite(in: entry.event.content) == sent.eventId ? entry.key.sender : nil
        })
        let message: String?
        if answered {
            message = nil
        } else if sent.invitees.isSubset(of: declinedBy) {
            message = sent.invitees.count == 1
                ? String(
                    localized: "\(inviteeName(sent, in: roomId)) declined the call.",
                    comment: "Call window: the person rung declined; the placeholder is their name")
                : String(localized: "Everyone you called declined.", comment: "Call window: every person rung declined")
        } else if now >= sent.expiresAt {
            message = sent.invitees.count == 1
                ? String(
                    localized: "\(inviteeName(sent, in: roomId)) didn't answer.",
                    comment: "Call window: the person rung didn't answer in time; the placeholder is their name")
                : String(localized: "No one answered.", comment: "Call window: nobody rung answered in time")
        } else {
            return
        }
        sent.isSettled = true
        sent.expiryCheck?.cancel()
        sentInvites[roomId] = sent
        guard let message, callService?.activeCallRoomId == roomId else { return }
        await activeCallViewModel?.endUnansweredCall(message)
    }

    private func inviteeName(_ sent: SentInvite, in roomId: RoomId) -> String {
        guard let invitee = sent.invitees.first else { return "" }
        return storedRoom(roomId)?.memberDetails[invitee]?.displayname ?? invitee.value
    }

    /// Re-check the rooms that are ringing when the first invite expires.
    private func scheduleRingExpiry() {
        ringExpiryTask?.cancel()
        guard let next = activeRings.values.map(\.expiresAt).min() else { return }
        let rooms = Array(activeRings.keys)
        ringExpiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow) + 0.1))
            guard !Task.isCancelled else { return }
            await self?.refreshRings(in: rooms)
        }
    }

    /// Decline `ring` (MSC4075) and stop it ringing here at once.
    func declineRing(_ ring: IncomingRing) async {
        declinedRingIds.insert(ring.id)
        activeRings[ring.roomId] = nil
        scheduleRingExpiry()
        guard let client else { return }
        do {
            _ = try await client.sendRingingEvent(
                roomId: ring.roomId, type: RTCRinging.declineEventType,
                content: RTCDecline.content(declining: ring.id),
                encrypted: storedRoom(ring.roomId)?.isEncrypted ?? false)
        } catch {
            RelayLog.calls.error(
                "Decline failed room=\(ring.roomId.value, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Ring the other member of a DM when starting its call with nobody
    /// else in it. MSC4075 lets clients invite on joining a slot, but only
    /// when no one else is joined.
    func ringForNewCall(roomId: String, intent: CallApplication.Intent) async {
        let matrixRoomId = RoomId(unchecked: roomId)
        guard let client, let userId = client.userId,
              let room = storedRoom(matrixRoomId), room.isDirect
        else { return }
        let others = room.memberDetails
            .filter { $0.key != userId && $0.value.membership == .join }
            .map(\.key).sorted { $0.value < $1.value }
        guard !others.isEmpty, !(await callJoinChoice(roomId: roomId)).isOngoing else { return }
        let sentAt = Date.now
        let invite = RTCInvite(
            slotId: CallApplication.slotId,
            senderTimestamp: Int(sentAt.timeIntervalSince1970 * 1000),
            mentionedUsers: others, legacyIntent: intent)
        do {
            let eventId = try await client.sendRingingEvent(
                roomId: matrixRoomId, type: RTCRinging.inviteEventType,
                content: invite.content, encrypted: room.isEncrypted)
            let expiresAt = sentAt.addingTimeInterval(Double(invite.lifetimeMs) / 1000)
            sentInvites[matrixRoomId] = SentInvite(
                slotId: CallApplication.slotId, eventId: eventId, invitees: Set(others),
                expiresAt: expiresAt,
                expiryCheck: Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0, expiresAt.timeIntervalSinceNow) + 0.5))
                    guard !Task.isCancelled, let self, let reader = self.storeReader else { return }
                    await self.settleSentInvite(in: matrixRoomId, reader: reader, now: .now)
                })
            RelayLog.calls.info(
                "Call invite sent room=\(roomId, privacy: .private(mask: .hash)) invitees=\(others.count, privacy: .public)")
        } catch {
            RelayLog.calls.error(
                "Call invite failed room=\(roomId, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Withdraw this client's invite for `roomId`'s call, if it sent one,
    /// so it stops ringing for anyone who hasn't answered.
    func withdrawCallInvite(roomId: String) async {
        let matrixRoomId = RoomId(unchecked: roomId)
        guard let client, let sent = sentInvites.removeValue(forKey: matrixRoomId) else { return }
        sent.expiryCheck?.cancel()
        let slotId = sent.slotId
        do {
            _ = try await client.sendRingingEvent(
                roomId: matrixRoomId, type: RTCRinging.inviteEventType,
                content: RTCInvite.withdrawalContent(slotId: slotId),
                encrypted: storedRoom(matrixRoomId)?.isEncrypted ?? false)
            RelayLog.calls.info("Call invite withdrawn room=\(roomId, privacy: .private(mask: .hash))")
        } catch {
            RelayLog.calls.error(
                "Call invite withdrawal failed room=\(roomId, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Stop `ring` ringing here without telling the caller, e.g. once the
    /// user accepts it (their membership then makes it inactive).
    func dismissRing(_ ring: IncomingRing) {
        declinedRingIds.insert(ring.id)
        activeRings[ring.roomId] = nil
        scheduleRingExpiry()
    }

    /// A view model for a MatrixRTC call in `roomId`, joining with
    /// `intent`'s media. Joining happens in `CallViewModel.connect()`,
    /// which subscribes to the coordinator's events before joining so no
    /// key or snapshot is missed.
    func prepareCall(roomId: String, intent: CallApplication.Intent) async throws -> CallViewModel {
        guard let callService, let client, let userId = client.userId else {
            throw RelayError.notLoggedIn
        }
        let matrixRoomId = RoomId(unchecked: roomId)
        let application = CallViewModel.initialApplication(intent: intent)
        let coordinator = try await callService.makeCoordinator(
            roomId: matrixRoomId, application: application,
            refreshMembers: { [weak self] roomId in
                await self?.refreshRoomMembers(roomId: roomId)
            })
        let viewModel = CallViewModel(
            coordinator: coordinator,
            application: application,
            roomId: roomId,
            isRoomEncrypted: storedRoom(matrixRoomId)?.isEncrypted ?? false,
            localUserId: userId.value,
            displayName: { [weak self] user in
                self?.storedRoom(matrixRoomId)?.memberDetails[user]?.displayname
            },
            onEnd: { [weak self] in
                self?.callService?.endCall(roomId: matrixRoomId)
            },
            isNetworkConnected: { [weak self] in self?.isNetworkConnected ?? true },
            networkHealth: { [transport = client.transport] in await transport.networkHealth })
        activeCallViewModel = viewModel
        return viewModel
    }

    // MARK: - Room Administration

    /// Full room details (members, permissions, power levels), assembled
    /// live by the SDK. Inspector views show `cachedRoomDetails` first and
    /// use this result to refresh fields not represented in the store.
    func roomDetails(roomId: String) async -> RoomDetails? {
        guard let client else { return nil }
        let matrixRoomId = RoomId(unchecked: roomId)
        do {
            var details = try await client.rooms.roomDetails(
                matrixRoomId,
                localUser: client.userId,
                isDirect: storedRoom(matrixRoomId)?.isDirect ?? false)
            await scheduleRoomCacheUpdate(.rooms([matrixRoomId])).value
            let storedIsSpace = storedRoom(matrixRoomId)?.isSpace ?? false
            details.isDirect = RoomPresentation.presentsAsDirect(
                isDirect: details.isDirect,
                isSpace: storedIsSpace,
                canonicalAlias: details.canonicalAlias,
                joinedMemberCount: details.memberCount)
            return details
        } catch {
            RelayLog.store.warning(
                "Full room details failed, using cached store rows: \(error.localizedDescription, privacy: .private)")
            return await cachedRoomDetails(roomId: roomId)
        }
    }

    /// Best-effort room details and member roles from the local store.
    func cachedRoomDetails(roomId: String) async -> RoomDetails? {
        let matrixRoomId = RoomId(unchecked: roomId)
        guard let room = storedRoom(matrixRoomId) else { return nil }
        let members = await roomMemberDetails(roomId: matrixRoomId)
        return RoomDetails(
            id: room.roomId,
            name: room.name,
            topic: room.topic,
            avatarURL: room.avatarURL,
            isEncrypted: room.isEncrypted,
            isPublic: false,
            isDirect: room.presentsAsDirect,
            roomVersion: room.roomVersion,
            canonicalAlias: room.canonicalAlias,
            alternativeAliases: room.altAliases,
            memberCount: room.memberCount,
            members: members,
            pinnedEventIds: room.pinnedEventIds,
            joinRule: nil,
            historyVisibility: nil,
            permissions: nil,
            powerLevelSettings: nil
        )
    }

    /// Change a member's power level.
    func setMemberPowerLevel(roomId: String, userId: String, powerLevel: Int) async throws {
        guard let client else { return }
        try await client.roomState.setMemberPowerLevel(
            RoomId(unchecked: roomId), userId: UserId(unchecked: userId),
            powerLevel: powerLevel)
    }

    /// Replace the room's power-level thresholds (read-modify-write).
    func updatePowerLevelSettings(roomId: String, settings: RoomPowerLevelSettings) async throws {
        guard let client else { return }
        try await client.roomState.updatePowerLevelSettings(
            RoomId(unchecked: roomId), settings: settings)
    }

    /// Kick a member.
    func kickMember(roomId: String, userId: String, reason: String? = nil) async throws {
        guard let client else { return }
        try await client.rooms.kick(
            RoomId(unchecked: roomId), user: UserId(unchecked: userId), reason: reason)
    }

    /// Ban a member.
    func banMember(roomId: String, userId: String, reason: String? = nil) async throws {
        guard let client else { return }
        try await client.rooms.ban(
            RoomId(unchecked: roomId), user: UserId(unchecked: userId), reason: reason)
    }

    /// Unban a member.
    func unbanMember(roomId: String, userId: String) async throws {
        guard let client else { return }
        try await client.rooms.unban(
            RoomId(unchecked: roomId), user: UserId(unchecked: userId))
    }

    /// Invite a user to a room.
    func inviteUser(roomId: String, userId: String) async throws {
        guard let client else { return }
        try await client.rooms.invite(
            RoomId(unchecked: roomId), user: UserId(unchecked: userId))
    }

    /// Rename a room.
    func setRoomName(roomId: String, name: String) async throws {
        guard let client else { return }
        try await client.roomState.setName(RoomId(unchecked: roomId), name: name)
    }

    /// Retopic a room.
    func setRoomTopic(roomId: String, topic: String) async throws {
        guard let client else { return }
        try await client.roomState.setTopic(RoomId(unchecked: roomId), topic: topic)
    }

    /// Upload a room avatar.
    func uploadRoomAvatar(roomId: String, mimeType: String, data: Data) async throws {
        guard let client else { return }
        let mxc = try await client.media.upload(data, mimeType: mimeType)
        try await client.roomState.setAvatar(RoomId(unchecked: roomId), url: mxc)
    }

    /// Clear a room's avatar.
    func removeRoomAvatar(roomId: String) async throws {
        guard let client else { return }
        _ = try await client.roomState.sendStateEvent(
            RoomId(unchecked: roomId), type: "m.room.avatar", content: [:])
    }

    /// Change a room's join rule (`public`, `invite`, `knock`, ...).
    func updateJoinRule(roomId: String, rule: String) async throws {
        guard let client else { return }
        _ = try await client.roomState.sendStateEvent(
            RoomId(unchecked: roomId), type: "m.room.join_rules",
            content: ["join_rule": .string(rule)])
    }

    /// Change a room's history visibility.
    func updateHistoryVisibility(roomId: String, visibility: String) async throws {
        guard let client else { return }
        _ = try await client.roomState.sendStateEvent(
            RoomId(unchecked: roomId), type: "m.room.history_visibility",
            content: ["history_visibility": .string(visibility)])
    }

    /// Change a room's guest access (`forbidden` or `can_join`).
    func updateGuestAccess(roomId: String, access: String) async throws {
        guard let client else { return }
        try await client.roomState.setGuestAccess(
            RoomId(unchecked: roomId),
            access: RoomGuestAccess(rawValue: access)
        )
    }

    /// Publish or hide a room in the public directory.
    func updateRoomVisibility(roomId: String, isPublic: Bool) async throws {
        guard let client else { return }
        let visibility = isPublic ? "public" : "private"
        let _: EmptyResponse = try await client.transport.send(
            .put,
            path: "/_matrix/client/v3/directory/list/room/\(RoomId(unchecked: roomId).value)",
            body: AnyCodableDictionary(["visibility": .string(visibility)]),
            accessToken: await client.session.accessToken)
    }

    /// Set the canonical alias and alternative aliases.
    func updateCanonicalAlias(roomId: String, alias: String?, altAliases: [String]) async throws {
        guard let client else { return }
        var content: [String: AnyCodable] = [
            "alt_aliases": .array(altAliases.map { .string($0) })
        ]
        if let alias {
            content["alias"] = .string(alias)
        }
        _ = try await client.roomState.sendStateEvent(
            RoomId(unchecked: roomId), type: "m.room.canonical_alias",
            content: content)
    }

    /// Publish a room alias. Returns false when the alias is taken.
    @discardableResult
    func publishRoomAlias(roomId: String, alias: String) async throws -> Bool {
        guard let client else { return false }
        try await client.rooms.publishAlias(
            RoomAlias(unchecked: alias), roomId: RoomId(unchecked: roomId))
        return true
    }

    /// Delete a room alias.
    func removeRoomAlias(_ alias: String) async throws {
        guard let client else { return }
        try await client.rooms.removeAlias(RoomAlias(unchecked: alias))
    }

    /// Whether a room alias is available.
    func isRoomAliasAvailable(_ alias: String) async throws -> Bool {
        guard let client else { return false }
        return try await client.rooms.isAliasAvailable(RoomAlias(unchecked: alias))
    }

    // MARK: - Directory & Search

    /// The server name (`host[:port]`) of the connected homeserver, if logged in.
    func homeServerName() -> String? {
        localServerName
    }

    /// List public rooms, optionally filtered by search text.
    /// Pass a `server` to browse that server's directory through the
    /// logged-in homeserver (federation-backed third-party directory
    /// lookup, e.g. `matrixrooms.info`). Pass nil for the local directory.
    /// Returns the page plus the cursor for the next page, if any.
    func publicRooms(
        filter: String? = nil, limit: Int = 100, since: String? = nil,
        server: String? = nil
    ) async throws -> (rooms: [PublicRoomEntry], nextBatch: String?) {
        guard let client else { return ([], nil) }
        let response = try await client.rooms.publicRooms(
            limit: limit, since: since, server: server, filter: filter)
        return (response.chunk, response.nextBatch)
    }

    /// Join a room by ID or alias.
    @discardableResult
    func joinRoom(
        idOrAlias: String, name: String? = nil, topic: String? = nil,
        avatarURL: MXCURI? = nil, canonicalAlias: String? = nil,
        isSpace: Bool = false
    ) async throws -> RoomId {
        guard let client else { throw MatrixError.notAuthenticated }
        let requestedRoomId = idOrAlias.hasPrefix("!") ? idOrAlias : nil
        if let requestedRoomId {
            pendingJoinedRoomHistoryBackfills.insert(requestedRoomId)
        }
        let roomId: RoomId
        do {
            if let requestedRoomId {
                roomId = try await client.joinRoom(RoomId(unchecked: requestedRoomId))
            } else {
                roomId = try await client.joinRoom(RoomAlias(unchecked: idOrAlias))
            }
        } catch {
            if let requestedRoomId {
                pendingJoinedRoomHistoryBackfills.remove(requestedRoomId)
            }
            throw error
        }
        if requestedRoomId == nil {
            pendingJoinedRoomHistoryBackfills.insert(roomId.value)
        }
        publishPendingJoinedRoom(
            roomId, name: name, topic: topic, avatarURL: avatarURL,
            canonicalAlias: canonicalAlias ?? (idOrAlias.hasPrefix("#") ? idOrAlias : nil),
            isSpace: isSpace)
        if syncController.usingSlidingSync {
            let requiredState = SlidingSyncClient.defaultLists["main"]?.requiredState
            await client.slidingSync.subscribe(roomId, requiredState: requiredState)
        }
        return roomId
    }

    private func publishPendingJoinedRoom(
        _ roomId: RoomId, name: String? = nil, topic: String? = nil,
        avatarURL: MXCURI? = nil, canonicalAlias: String? = nil,
        isSpace: Bool = false
    ) {
        pendingRoomLeaves.cancel(roomId.value)
        guard !cachedRooms.contains(where: { $0.roomId == roomId }) else { return }
        var room = RelayRoom(
            roomId: roomId,
            displayName: name ?? canonicalAlias ?? roomId.value)
        room.name = name
        room.topic = topic
        room.avatarURL = avatarURL
        room.canonicalAlias = canonicalAlias
        room.isSpace = isSpace
        room.isPendingJoin = true
        pendingJoinedRooms[roomId.value] = room
    }

    private func mergedPendingJoin(_ room: RelayRoom) -> RelayRoom {
        guard let pending = pendingJoinedRooms[room.id] else { return room }
        var room = room
        if room.name == nil { room.name = pending.name }
        if room.topic == nil { room.topic = pending.topic }
        if room.avatarURL == nil { room.avatarURL = pending.avatarURL }
        if room.canonicalAlias == nil { room.canonicalAlias = pending.canonicalAlias }
        if room.displayName == room.roomId.value {
            room.displayName = pending.displayName
        }
        room.isSpace = room.isSpace || pending.isSpace
        room.isPendingJoin = true
        return room
    }

    /// The image behind a custom emoticon in message text, as a scaled
    /// thumbnail, or nil when it can't be fetched.
    func emoticonImage(mxcURI: String) async -> NSImage? {
        let download = MediaFileHelper.Download(mxcURL: mxcURI, filename: "emoticon")
        guard let data = await mediaThumbnail(download, width: 96, height: 96) else { return nil }
        return NSImage(data: data)
    }

    // MARK: - Stickers

    /// Account-data type holding the user's own sticker pack: an image pack
    /// in `m.room.image_pack` content shape, kept on the account because the
    /// spec defines packs only for rooms.
    static let ownStickerPackType = "app.subpop.relay.sticker_pack"

    /// The user's own sticker pack as last synced, empty when there is none.
    func ownStickerPack() -> ImagePackContent {
        guard let content = try? storeReader?.accountData(Self.ownStickerPackType) else {
            return ImagePackContent()
        }
        return Self.stickerPack(from: content)
    }

    /// Image packs the room advertises, in the spec's priority order.
    ///
    /// The first request for a room in a session reconciles the stored packs
    /// with the room's full state: sync only sends a pack when it changes, so
    /// packs that predate the local store would otherwise never appear.
    func imagePacks(for roomId: RoomId) async -> [ImagePack] {
        guard let reader = storeReader else { return [] }
        if let client, let writer = storeWriter,
            imagePackRefreshedRooms.insert(roomId).inserted
        {
            do {
                let state = try await client.roomState.getState(roomId)
                try await writer.refreshImagePacks(roomId: roomId, state: state)
            } catch {
                imagePackRefreshedRooms.remove(roomId)
                RelayLog.store.warning(
                    "Image pack refresh failed: \(error.localizedDescription, privacy: .private)")
            }
        }
        let packs = try? await Task.detached(priority: .userInitiated) {
            try reader.imagePacks(for: roomId)
        }.value
        return packs ?? []
    }

    /// Uploads an image and adds it to the user's own sticker pack under
    /// `shortcode`, returning the updated pack. The image is stored unencrypted,
    /// as pack images are. `onProgress` receives the upload fraction (0 to 1).
    func addOwnSticker(
        data: Data, mimeType: String, filename: String, shortcode: String, body: String,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> ImagePackContent {
        guard let client else { throw MatrixError.notAuthenticated }
        let mxc = try await client.media.upload(
            data, mimeType: mimeType, filename: filename, onProgress: onProgress)
        var info = MediaInfo(
            mimeType: mimeType, size: data.count,
            isAnimated: ImageAnimation.isAnimated(imageData: data))
        if let pixels = StickerPackEditing.pixelSize(of: data) {
            let size = StickerPackEditing.displaySize(
                pixelWidth: pixels.width, pixelHeight: pixels.height)
            info.width = size.width
            info.height = size.height
        }
        var pack = try await currentOwnStickerPack(client)
        pack.images[shortcode] = ImagePackImage(
            url: mxc.value, body: body.isEmpty ? nil : body, info: info)
        try await saveOwnStickerPack(pack, client: client)
        return pack
    }

    /// Removes a sticker from the user's own sticker pack, returning the
    /// updated pack.
    func removeOwnSticker(shortcode: String) async throws -> ImagePackContent {
        guard let client else { throw MatrixError.notAuthenticated }
        var pack = try await currentOwnStickerPack(client)
        pack.images[shortcode] = nil
        try await saveOwnStickerPack(pack, client: client)
        return pack
    }

    /// The pack on the server: edits start from it, not the synced copy, so
    /// a change made on another device isn't overwritten.
    private func currentOwnStickerPack(_ client: MatrixClient) async throws -> ImagePackContent {
        Self.stickerPack(from: try await client.accountData.get(Self.ownStickerPackType) ?? [:])
    }

    private func saveOwnStickerPack(_ pack: ImagePackContent, client: MatrixClient) async throws {
        let encoded = try JSONEncoder().encode(pack)
        let content = try JSONDecoder().decode([String: AnyCodable].self, from: encoded)
        try await client.accountData.put(Self.ownStickerPackType, content: content)
    }

    private static func stickerPack(from content: [String: AnyCodable]) -> ImagePackContent {
        guard let data = try? JSONEncoder().encode(content),
            let pack = try? JSONDecoder().decode(ImagePackContent.self, from: data)
        else { return ImagePackContent() }
        return pack
    }

    /// Preview a room's metadata and recent messages without joining.
    func roomPreview(roomId: String) async -> RoomPreview? {
        guard let client else { return nil }
        return try? await client.rooms.preview(RoomId(unchecked: roomId))
    }

    /// Search plaintext message bodies in the normalized local store.
    func searchStoredMessages(
        term: String, roomId: RoomId? = nil
    ) async throws -> [MessageSearchResult] {
        guard let reader = storeReader else { return [] }
        return try await Task.detached(priority: .userInitiated) {
            try reader.searchMessages(term: term, roomId: roomId)
        }.value
    }

    #if DEBUG
    /// The stored event as pretty-printed JSON, for the debug "Show Message
    /// Source" action, including its latest edit. Nil when the event isn't
    /// in the local store.
    func storedEventJSON(eventId: EventId) -> String? {
        guard let data = try? storeReader?.eventSourceJSON(eventId) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    #endif

    /// Server-side message search.
    func searchMessages(
        term: String, filter: MessageSearchFilter? = nil, from: String? = nil
    ) async throws -> (results: [MessageSearchResult], nextBatch: String?) {
        guard let client else { return ([], nil) }
        let (results, nextBatch, _) = try await client.search.search(
            term: term, filter: filter, from: from)
        let roomNames = Dictionary(
            uniqueKeysWithValues: (rooms + invitedRooms).map {
                ($0.roomId.value, $0.displayName)
            })
        let enrichedResults = results.map { result in
            var result = result
            if let roomName = roomNames[result.roomId.value] {
                result.roomName = roomName
            }
            return result
        }
        return (enrichedResults, nextBatch)
    }

    // MARK: - Rooms & Spaces

    /// Create a room or space.
    func createRoom(
        name: String, topic: String? = nil, address: String? = nil,
        isPublic: Bool = false, isEncrypted: Bool = true, isSpace: Bool = false,
        parentSpaceId: String? = nil, isDirect: Bool = false,
        avatarData: Data? = nil, avatarMimeType: String? = nil
    ) async throws -> String {
        guard let roomOperations else { throw RelayError.notLoggedIn }
        return try await roomOperations.createRoom(
            name: name, topic: topic, address: address,
            isPublic: isPublic, isEncrypted: isEncrypted, isSpace: isSpace,
            parentSpaceId: parentSpaceId, isDirect: isDirect,
            avatarData: avatarData, avatarMimeType: avatarMimeType)
    }

    /// Open or create a direct-message room with a user.
    ///
    /// Returns the ID of an existing joined DM whose members are exactly
    /// this user and the local user. Otherwise creates a new private,
    /// encrypted DM room, invites the user, and records the room in our
    /// own `m.direct` (best effort, like ``createRoom(isDirect:)``).
    func createDirectMessage(userId: String) async throws -> String {
        guard let roomOperations else { throw RelayError.notLoggedIn }
        return try await roomOperations.createDirectMessage(userId: userId, joinedRooms: rooms)
    }

    /// Add a room to a space.
    ///
    /// The child edge carries the local server as `via` so other users can
    /// route joins into the child.
    func addChildToSpace(childId: String, spaceId: String) async throws {
        try await roomOperations?.addChildToSpace(childId: childId, spaceId: spaceId)
    }

    /// Remove a room from a space.
    func removeChildFromSpace(childId: String, spaceId: String) async throws {
        try await roomOperations?.removeChildFromSpace(childId: childId, spaceId: spaceId)
    }

    /// A space's children hierarchy page plus the current level's
    /// direct child IDs and edges, and the next-page cursor, if any.
    ///
    /// The edges carry each direct child's `order` hint and timestamp for
    /// spec-compliant ordering of the current level.
    ///
    /// Fetched pages persist through the store writer (via the SDK's
    /// room-state provider), so the next open renders from
    /// ``cachedSpaceHierarchy(spaceId:)`` without a network round trip.
    func spaceHierarchy(
        spaceId: String, since: String? = nil
    ) async throws -> (
        children: [SpaceChild],
        directChildIds: Set<String>,
        directChildren: [SpaceChildEdge],
        nextBatch: String?
    ) {
        guard let roomOperations else { return ([], [], [], nil) }
        return try await roomOperations.spaceHierarchy(spaceId: spaceId, since: since)
    }

    /// Last-fetched hierarchy rows for a space from the local store (no
    /// network), plus the level's direct-child edges and the next-page
    /// cursor, if any. Empty when the space was never opened (or the cache
    /// was rebuilt since).
    func cachedSpaceHierarchy(spaceId: String) -> (
        children: [SpaceChild],
        directChildren: [SpaceChildEdge],
        nextBatch: String?
    ) {
        guard let container = roomStore.container else { return ([], [], nil) }
        let context = ModelContext(container)
        let id = spaceId
        guard let row = try? context.fetch(
            FetchDescriptor<SDRoom>(
                predicate: #Predicate { $0.roomId == id })).first
        else { return ([], [], nil) }
        return (
            row.decodedHierarchyChildren(),
            row.decodedHierarchyDirectChildren(),
            row.hierarchyNextBatch)
    }

    /// Spaces the user can add children to.
    func editableSpaces() async throws -> [EditableSpace] {
        guard let roomOperations else { return [] }
        return try await roomOperations.editableSpaces()
    }

    /// Joined children listed while leaving a space.
    func leaveCandidates(spaceId: String) async throws -> [LeaveSpaceChild] {
        guard let roomOperations else { return [] }
        return try await roomOperations.leaveCandidates(spaceId: spaceId)
    }

    /// Leave a space and optionally its joined children.
    func leaveSpace(spaceId: String, leaveChildren: [String] = []) async throws -> [LeaveSpaceChild] {
        var leftovers: [LeaveSpaceChild] = []
        do {
            leftovers = try await leaveCandidates(spaceId: spaceId)
        } catch {
            // Best effort: still leave the space itself.
        }
        for childId in leaveChildren {
            try? await leaveRoom(id: childId)
        }
        try await leaveRoom(id: spaceId)
        return leftovers
    }

    /// Pinned messages as display-ready events.
    func pinnedMessages(roomId: String) async -> [ObservableTimelineEvent] {
        guard let client, let room = storedRoom(RoomId(unchecked: roomId)) else { return [] }
        var rendered: [ObservableTimelineEvent] = []
        for id in room.pinnedEventIds {
            guard let eventId = try? EventId(id),
                  let event = try? await client.messages.event(room.roomId, eventId)
            else { continue }
            rendered.append(ObservableTimelineEvent.make(
                from: event, localUser: client.userId,
                members: room.memberDetails))
        }
        return rendered
    }

    /// Whether a user is on the ignore list.
    func isUserIgnored(userId: String) async -> Bool {
        guard let client else { return false }
        return (try? await client.accountData.ignoredUsers().contains(
            UserId(unchecked: userId))) ?? false
    }

    /// Ignore a user.
    func ignoreUser(userId: String) async throws {
        guard let client else { return }
        try await client.accountData.setIgnored(UserId(unchecked: userId), ignored: true)
    }

    /// Unignore a user.
    func unignoreUser(userId: String) async throws {
        guard let client else { return }
        try await client.accountData.setIgnored(UserId(unchecked: userId), ignored: false)
    }

    /// Refresh the share extension's room cache (best effort, background).
    func refreshShareRoomCache() {
        // Snapshot plain values first: the sweep runs detached (off the
        // main actor), where MainActor-isolated room properties are
        // unreachable.
        struct ShareSnapshot: Sendable {
            var id: String
            var name: String
            var isDirect: Bool
            var avatarMXC: String?
            var lastActivity: Date?
        }
        let snapshot: [ShareSnapshot] = rooms.compactMap { room in
            guard room.membership == .join, room.isSpace == false else { return nil }
            return ShareSnapshot(
                id: room.roomId.value,
                name: room.displayName,
                isDirect: room.presentsAsDirect,
                avatarMXC: room.presentingAvatarURL?.value,
                lastActivity: room.latestMessage?.timestamp)
        }
        Task.detached(priority: .background) { [weak self] in
            guard let self else { return }
            var shareable: [ShareableRoom] = []
            for room in snapshot {
                let avatarData: Data?
                if let mxc = room.avatarMXC {
                    avatarData = await self.mediaService.shareCacheAvatarData(
                        mxcURL: mxc, size: 72, client: self.client)
                } else {
                    avatarData = nil
                }
                shareable.append(ShareableRoom(
                    id: room.id,
                    name: room.name,
                    isDirect: room.isDirect,
                    avatarData: avatarData,
                    lastActivityTimestamp: room.lastActivity))
            }
            PendingShareStore.writeRoomCache(shareable)
        }
    }

    /// Refresh the share extension's room cache on a slow poll. A 60s
    /// poll is plenty fresh for a share picker and allocates nothing
    /// between fires. Session teardown cancels via `stopTasks()`.
    private func startShareRoomCacheWatcher() {
        guard client != nil, shareCacheWatchTask == nil else { return }
        shareCacheWatchTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                self.scheduleShareRoomCacheRefresh()
            }
        }
    }

    /// Schedule a share-cache refresh after a short debounce, so sync
    /// bursts don't hammer the app-group container.
    private func scheduleShareRoomCacheRefresh() {
        shareCacheDebounceTask?.cancel()
        shareCacheDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            self.refreshShareRoomCache()
        }
    }

    // MARK: - Message retention

    /// Run the retention trim now, then once a day. Session teardown
    /// cancels via `stopTasks()`.
    private func startRetentionMonitor() {
        guard client != nil, retentionTask == nil else { return }
        retentionTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                await self.trimToRetention()
                try? await Task.sleep(for: .seconds(24 * 60 * 60))
            }
        }
    }

    /// Trim locally cached events older than the "Keep messages"
    /// setting. Local only: nothing is deleted on the server, and each
    /// room keeps its newest messages regardless of age (see
    /// `MatrixStoreWriter.trimEvents`). No-op for Forever.
    func trimToRetention() async {
        let raw = UserDefaults.standard.string(forKey: Self.messageRetentionKey)
        let retention = raw.flatMap(MessageRetention.init(rawValue:)) ?? .forever
        guard let cutoff = retention.cutoff(), let writer = storeWriter else { return }
        do {
            let trimmed = try await writer.trimEvents(olderThan: cutoff)
            guard !trimmed.isEmpty else { return }
            for roomId in trimmed {
                bumpRevision(roomId)
            }
            scheduleRoomCacheUpdate(.rooms(Set(trimmed)))
            RelayLog.store.info(
                "Retention trim (\(retention.rawValue, privacy: .public)) pruned \(trimmed.count) rooms")
            recordActivity("Trimmed cached messages in \(trimmed.count) rooms")
        } catch {
            RelayLog.store.error(
                "Retention trim failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Donate an outgoing-message intent so the system share sheet
    /// suggests this conversation. Best effort; failures are silent.
    func donateOutgoingInteraction(roomId: String) {
        guard let room = rooms.first(where: { $0.roomId.value == roomId }) else { return }
        intentDonation.donateOutgoingMessage(roomId: roomId, roomName: room.displayName)
    }

    // MARK: - Timeline sends

    /// The message namespace client for timeline paging backends
    /// (`FocusedTimeline`/`ThreadTimeline`).
    var messageClient: MessageClient? {
        client?.messages
    }

    /// Room crypto for detached-window decryption.
    var roomCrypto: RoomCrypto? {
        client?.roomCrypto
    }

    /// This session's user ID.
    var localUserId: UserId? {
        client?.userId
    }

    /// Decrypt one event in a room, for detached timeline windows.
    func decryptEvent(_ event: MessageEvent, in roomId: RoomId) async -> MessageEvent? {
        guard let client else { return nil }
        return await client.roomCrypto.decryptRoomEvent(event, in: roomId)
    }

    /// Failure details for one encrypted timeline event, when available.
    func decryptionFailure(
        roomId: RoomId, eventId: EventId
    ) async -> RoomCrypto.DecryptionFailure? {
        guard let client else { return nil }
        return await client.decryptionFailure(roomId: roomId, eventId: eventId)
    }

    /// Current user's room permissions, including creator privileges.
    func roomPermissions(roomId: RoomId) async -> RoomPermissions? {
        guard let client, let localUser = client.userId else { return nil }
        return try? await client.rooms.roomPermissions(roomId, localUser: localUser)
    }

    /// Power-level content for a room, if fetchable. Thin facade
    /// routing over the namespace client (no domain logic).
    func roomPowerLevels(roomId: RoomId) async -> [String: AnyCodable]? {
        guard let client else { return nil }
        return try? await client.roomState.powerLevels(roomId)
    }

    /// Start a poll (MSC3381 m.poll.start) in a room. The poll card appears
    /// as a local echo before transport begins.
    func startPoll(
        roomId: RoomId, question: String, options: [String],
        maxSelections: Int, kind: PollKind
    ) async {
        let answers = options.enumerated().map { index, text in
            PollStartContent.Answer(id: "\(index)", text: text)
        }
        let content = PollStartContent(
            question: question, kind: kind,
            maxSelections: max(1, maxSelections), answers: answers)
        await messageSender?.startPoll(
            roomId, content: content,
            onEchoStaged: { [weak self] in
                Task { @MainActor in self?.bumpRevision(roomId) }
            })
    }

    /// Bump one room's revision so its timeline refreshes. Used after
    /// local-only store mutations (e.g. read markers) that change
    /// rendered state without a sync delta to announce them.
    private func bumpCallState(_ roomId: RoomId) {
        callStateRevisions[roomId.value, default: 0] += 1
    }

    func bumpRevision(_ roomId: RoomId) {
        roomRevisions[roomId.value, default: 0] += 1
    }

    // MARK: - Private

    private func adopt(client: MatrixClient, userId: String, generation: UUID) async {
        guard sessionPersistence.generation == generation else { return }
        self.client = client
        verificationService = RelayVerificationService(client: client)
        roomOperations = RelayRoomOperations(client: client)
        callService = RelayCallService(client: client, onSupportChange: { [weak self] in
            self?.rtcSupportRevision += 1
        })
        authState = .loggedIn(userId: userId)
        remoteSignOutNoticed = false
        resetActivityState()
        let isOIDC = await client.session.isOIDC
        let hasRefreshToken = await client.session.refreshToken != nil
        guard sessionPersistence.generation == generation, self.client === client else { return }
        RelayLog.session.debug(
            "Session adopted oidc=\(isOIDC, privacy: .public) hasRefreshToken=\(hasRefreshToken, privacy: .public)")
        startNetworkMonitor()
        // Publish device keys + one-time keys so peers can resolve this
        // device (verification requests otherwise go unanswered), then
        // route to-device crypto traffic and restore room keys. Bootstrap
        // failures are non-fatal: plaintext sync still works.
        do {
            try await RelayVerificationService.bootstrapEncryption(
                on: client, keystore: keychain)
            await client.secrets.autoload()
            guard sessionPersistence.generation == generation, self.client === client else { return }
            RelayLog.session.debug("Device keys published")
            recordActivity("Device keys published")
        } catch {
            guard sessionPersistence.generation == generation, self.client === client else { return }
            RelayLog.session.warning(
                "Encryption bootstrap failed: \(error.localizedDescription, privacy: .private)")
            recordActivity("Encryption bootstrap failed")
        }
        await client.setRoomKeySharingPolicy(.crossSignedOnly)
        await client.configureEncryption()
        guard sessionPersistence.generation == generation, self.client === client else { return }
        // Attach the normalized store before the first sync: every delta
        // persists through the writer, and the stored cursor turns the
        // first sync incremental on relaunch. Rooms render from disk
        // immediately (see `scheduleRoomCacheUpdate(.full)`), before sync completes.
        await openStore(for: client)
        guard sessionPersistence.generation == generation, self.client === client else { return }
        scheduleRoomCacheUpdate(.full)
        RelayLog.store.debug("Store attached")
        syncState = .syncing
        do {
            RelayLog.sync.debug("Starting initial sync")
            try await initialSyncRoundTrip()
            guard sessionPersistence.generation == generation, self.client === client else { return }
            RelayLog.sync.debug("Initial sync request done")
            await scheduleRoomCacheUpdate(.full).value
            guard sessionPersistence.generation == generation, self.client === client else { return }
            // Heal rooms whose avatar update sync missed (e.g. delivered
            // only inside a timeline window): one cheap state-event fetch
            // each. DMs are skipped since they present a member avatar.
            for room in rooms
                where room.avatarURL == nil && !room.presentsAsDirect
            {
                guard sessionPersistence.generation == generation, self.client === client else { return }
                if await healMissingAvatar(roomId: room.roomId) {
                    RelayLog.store.info(
                        "Healed missing room avatar room=\(room.roomId.value, privacy: .private(mask: .hash))")
                }
            }
            guard sessionPersistence.generation == generation, self.client === client else { return }
            await persistSessionLoudly(
                for: client, context: "initial sync", generation: generation)
            guard sessionPersistence.generation == generation, self.client === client else { return }
            hasLoadedRooms = true
            syncState = .running
            RelayLog.sync.info("Initial sync completed")
            recordActivity("Initial sync completed")
            startVerificationMonitors()
            startNotificationMonitor()
            await refreshVerificationState()
            guard sessionPersistence.generation == generation, self.client === client else { return }
            Task { @MainActor [weak self, client] in
                let count = await client.retryTimelineDecryption()
                guard let self, let currentClient = self.client,
                      currentClient === client, count > 0
                else { return }
                for room in self.rooms {
                    self.bumpRevision(room.roomId)
                }
                self.scheduleRoomCacheUpdate(.full)
                RelayLog.store.info(
                    "Startup retry decrypted \(count, privacy: .public) stored events")
                self.recordActivity("Retried decryption for stored messages")
            }
        } catch is CancellationError {
            guard sessionPersistence.generation == generation, self.client === client else { return }
            // The caller went away mid-sync (e.g. a torn-down view task),
            // not a sync failure: leave state alone, the live loop starting
            // below takes over.
            RelayLog.sync.debug("Initial sync cancelled by caller")
            recordActivity("Initial sync cancelled")
        } catch {
            guard sessionPersistence.generation == generation, self.client === client else { return }
            RelayLog.sync.error(
                "Initial sync failed: \(error.localizedDescription, privacy: .private)")
            if Self.isSessionInvalidation(error) {
                await confirmSessionInvalidation(
                    source: "initial sync", softLogout: Self.softLogoutHint(error))
            } else {
                syncState = .error(error.localizedDescription)
                syncStats.recordError(error.localizedDescription)
                recordActivity("Initial sync failed")
            }
        }
        // The live loop starts regardless: a failed initial sync (e.g. a
        // cancelled login-transition task) must not leave the client
        // without sync forever. `startSyncLoop` is idempotent. Notification
        // modes hydrate here rather than in the success branch above so a
        // cancelled or failed initial sync cannot leave the cache empty
        // for the session (which would drop mute markers and mute-based
        // badge suppression). Refreshes are safe to repeat: entries are
        // keyed by room ID.
        await refreshNotificationModes()
        guard sessionPersistence.generation == generation, self.client === client else { return }
        guard !remoteSignOutNoticed else { return }
        refreshShareRoomCache()
        startSessionServices()
    }

    private func startSyncLoop() {
        guard let client else { return }
        syncController.startLoop(
            client: client, slidingEnabled: isSlidingSyncEnabled,
            openRooms: openRoomSubscriptions,
            onError: { [weak self] error in self?.handleSyncLoopError(error) },
            checkLiveness: { [weak self] in await self?.checkSyncLiveness() })
        isUsingSlidingSync = syncController.usingSlidingSync
    }

    private func handleSyncLoopError(_ error: Error) {
        if Self.isSessionInvalidation(error) {
            let hint = Self.softLogoutHint(error)
            Task {
                await confirmSessionInvalidation(source: "sync loop", softLogout: hint)
            }
        } else {
            RelayLog.sync.error(
                "Sync loop stopped: \(error.localizedDescription, privacy: .private)")
            if syncState == .running {
                syncState = .error(error.localizedDescription)
                syncStats.recordError(error.localizedDescription)
                recordActivity("Sync loop stopped")
            }
        }
    }

    /// A dead sync stream can finish without throwing; probe before
    /// treating it as a remote sign-out, or restart a stalled connection.
    private func checkSyncLiveness() async {
        guard !syncController.stopRequested, !remoteSignOutNoticed,
            isNetworkConnected, didFinishStartupSync,
            let client, case .loggedIn = authState,
            syncState == .running
        else { return }
        guard !syncController.isRestarting else { return }
        let status = syncController.usingSlidingSync ? client.slidingSyncStatus : client.syncStatus
        guard case .idle = status else {
            if syncStats.isStalled(restartedAt: syncController.lastRestartAt) {
                await restartSync(reason: "no sync response")
            }
            return
        }
        await verifySessionAfterSyncDeath()
    }

    /// One-shot `whoami` probe: only a rejected token proves remote
    /// sign-out. Anything else restarts the loop.
    private func verifySessionAfterSyncDeath() async {
        guard let client, !remoteSignOutNoticed else { return }
        do {
            _ = try await client.auth.whoAmI()
            RelayLog.sync.warning("Sync loop ended with a live token; restarting")
            recordActivity("Sync loop restarted")
            startSyncLoop()
        } catch {
            if Self.isSessionInvalidation(error) {
                handleRemoteSignOut(
                    softLogout: Self.softLogoutHint(error), source: "liveness probe")
            } else {
                RelayLog.sync.warning(
                    "Sync liveness probe failed, restarting loop: \(error.localizedDescription, privacy: .private)")
                startSyncLoop()
            }
        }
    }

    /// Whether `error` is a dead or absent access token
    /// (`M_UNKNOWN_TOKEN`). MatrixKit surfaces this from any
    /// authenticated call: sync, token refresh, and one-shot fetches.
    /// Nonisolated: also consulted from the `@Sendable` token
    /// refresher installed on the transport.
    nonisolated static func isSessionInvalidation(_ error: Error) -> Bool {
        guard let matrixError = error as? MatrixError else { return false }
        if case .unknownToken = matrixError { return true }
        return false
    }

    /// The response's `soft_logout` hint carried by an unknown-token
    /// error (nil when absent or when `error` is not one).
    static func softLogoutHint(_ error: Error) -> Bool? {
        guard let matrixError = error as? MatrixError,
            case .unknownToken(let softLogout) = matrixError
        else { return nil }
        return softLogout
    }

    /// Confirm a suspected session invalidation before arming the
    /// sign-out alert. The transport already retried once past a
    /// refresh, but a rotation may still have been in flight, so one
    /// explicit `whoami` probe decides: a live token resumes the
    /// session (persisting any rotated tokens); only a second
    /// rejection arms the alert. Anything else leaves the session
    /// frozen with an error state instead of signing out.
    private func confirmSessionInvalidation(source: String, softLogout: Bool?) async {
        guard let client, !remoteSignOutNoticed else { return }
        do {
            _ = try await client.auth.whoAmI()
            RelayLog.session.warning(
                "Session probe succeeded after \(source, privacy: .public); resuming sync")
            recordActivity("Session probe succeeded; sync resumed")
            await persistSessionLoudly(for: client, context: "session probe")
            stopTasks()
            await stopSDKSync()
            syncState = .running
            startSessionServices()
        } catch {
            if Self.isSessionInvalidation(error) {
                handleRemoteSignOut(
                    softLogout: Self.softLogoutHint(error), source: source)
            } else {
                RelayLog.session.error(
                    "Session probe failed (\(source, privacy: .public)): \(error.localizedDescription, privacy: .private)")
                syncState = .error(error.localizedDescription)
                syncStats.recordError(error.localizedDescription)
                recordActivity("Session probe failed")
            }
        }
    }

    /// Retry the session after the sign-out alert is dismissed without
    /// signing out (Escape, window teardown, app quit). Never destroys
    /// anything: a live token resumes the session, a still-dead token
    /// keeps the alert armed, and anything else stands the alert down
    /// with an error state. Safe to call during termination.
    func retrySessionAfterRemoteSignOut() async {
        guard remoteSignOutNoticed, let client else { return }
        do {
            _ = try await client.auth.whoAmI()
            RelayLog.session.info("Session retry succeeded; resuming sync")
            recordActivity("Session retry succeeded; sync resumed")
            await persistSessionLoudly(for: client, context: "session retry")
            remoteSignOutNoticed = false
            stopTasks()
            await stopSDKSync()
            syncState = .running
            startSessionServices()
        } catch {
            if Self.isSessionInvalidation(error) {
                RelayLog.session.error(
                    "Session retry failed: token still rejected; keeping sign-out alert armed")
            } else {
                RelayLog.session.error(
                    "Session retry inconclusive: \(error.localizedDescription, privacy: .private)")
                remoteSignOutNoticed = false
                syncState = .error(error.localizedDescription)
                syncStats.recordError(error.localizedDescription)
                recordActivity("Session retry inconclusive")
            }
        }
    }

    /// (Re)start the long-lived per-session services `stopTasks()`
    /// tears down. Idempotent: every starter guards on its task handle.
    private func startSessionServices() {
        startNetworkMonitor()
        startWakeObserver()
        startVerificationMonitors()
        startNotificationMonitor()
        startShareRoomCacheWatcher()
        didFinishStartupSync = true
        startSyncLoop()
        scheduleTokenRefresh()
        startRetentionMonitor()
    }

    private func installTokenRefresher(
        on client: MatrixClient, generation: UUID
    ) async {
        // MatrixKit invokes this on an authenticated request's unknown-token
        // retry. Persist here as well as in the scheduled refresh path below.
        await client.transport.setTokenRefresher { [weak self, weak client] in
            guard let client else { return .rejected }
            let starting = await client.session.credentials
            let startingFingerprint = await RelaySessionPersistence.fingerprint(of: starting.refreshToken)
            RelayLog.session.debug(
                "Reactive token refresh starting refreshToken=\(startingFingerprint, privacy: .public)")
            do {
                try await client.auth.refresh()
                if let self {
                    await self.persistRefreshedSession(for: client, generation: generation)
                }
            } catch {
                let rejected = await client.session.credentials
                let rejectedFingerprint = await RelaySessionPersistence.fingerprint(of: rejected.refreshToken)
                RelayLog.session.warning(
                    "Automatic session token refresh failed refreshToken=\(rejectedFingerprint, privacy: .public): \(error.localizedDescription, privacy: .private)")
                // A rejected refresh token is dead server-side: report it so
                // the transport fails fast instead of re-attempting. Anything
                // else (e.g. a network failure) may recover on a later pass.
                return Self.isSessionInvalidation(error) ? .rejected : .transient
            }
            let token = await client.session.accessToken
            return token.isEmpty ? .rejected : .refreshed(token)
        }
    }

    private func persistRefreshedSession(
        for client: MatrixClient, generation: UUID
    ) async {
        guard sessionPersistence.generation == generation else { return }
        await persistSessionLoudly(
            for: client, context: "token refresh", generation: generation)
    }

    /// Freeze the session after the homeserver rejects our token: stop
    /// all loops and raise the blocking sign-out alert. Idempotent:
    /// sync, refresh, and one-shot failures converge here. The alert
    /// itself is non-destructive — only its explicit Sign Out button
    /// wipes the session (see `retrySessionAfterRemoteSignOut`).
    func handleRemoteSignOut(softLogout: Bool? = nil, source: String = "unspecified") {
        guard !remoteSignOutNoticed else { return }
        remoteSignOutNoticed = true
        syncState = .idle
        stopTasks()
        Task { await stopSDKSync() }
        syncStats.recordError("Session signed out remotely")
        recordActivity("Session signed out remotely")
        RelayLog.session.error(
            "Access token rejected (source: \(source, privacy: .public), soft logout: \(softLogout.map(String.init(describing:)) ?? "unknown", privacy: .public)): session signed out remotely"
        )
    }

    /// Restart the sync loop when the Labs sliding-sync preference
    /// changes mid-session. No-ops before startup completes or while
    /// offline (reconnect restarts via `startSyncIfNeeded`, which
    /// re-reads the preference), and when the running loop already
    /// matches the preference.
    private func applySyncModePreference() {
        guard let client, didFinishStartupSync, isNetworkConnected else { return }
        let wantSliding = isSlidingSyncEnabled && client.canUseSlidingSync
        guard wantSliding != syncController.usingSlidingSync else { return }
        syncController.cancelLoop(stopRequested: true)
        RelayLog.sync.info(
            "\(wantSliding ? "Switching to sliding sync" : "Switching to classic sync", privacy: .public)")
        Task {
            await client.stopSync()
            await client.stopSlidingSync()
            startSyncLoop()
        }
    }

    /// Proactively rotate tokens at two-thirds of the token's remaining
    /// lifetime and persist the rotation, so expiry never surfaces as a
    /// sync failure. Restored sessions carry their expiry (persisted as
    /// an absolute date, since the advertised lifetime goes stale while
    /// the app is quit); unknown lifetimes recheck every minute.
    /// Transport-level retry covers races in between. Sessions without
    /// a refresh token (servers that issue non-expiring access tokens)
    /// have nothing to rotate, so no loop runs.
    private func scheduleTokenRefresh() {
        refreshTask?.cancel()
        refreshTask = Task {
            guard await client?.session.refreshToken != nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(await tokenRefreshDelay()))
                guard !Task.isCancelled else { return }
                await refreshSessionTokens()
            }
        }
    }

    private func tokenRefreshDelay() async -> Double {
        guard
            let client,
            let expiresAt = await client.session.expiresAt
        else {
            return 60
        }
        return max(60, expiresAt.timeIntervalSinceNow * 2 / 3)
    }

    private func refreshSessionTokens() async {
        guard let client else { return }
        let starting = await client.session.credentials
        RelayLog.session.debug(
            "Scheduled token refresh starting refreshToken=\(RelaySessionPersistence.fingerprint(of: starting.refreshToken), privacy: .public)")
        do {
            try await client.auth.refresh()
            await persistSessionLoudly(for: client, context: "token refresh")
            RelayLog.session.debug("Session tokens refreshed")
        } catch {
            let rejected = await client.session.credentials
            RelayLog.session.warning(
                "Session token refresh failed refreshToken=\(RelaySessionPersistence.fingerprint(of: rejected.refreshToken), privacy: .public): \(error.localizedDescription, privacy: .private)")
            recordActivity("Session token refresh failed")
            if Self.isSessionInvalidation(error) {
                // The refresh token is dead; the access token may still
                // be alive, so probe before raising the sign-out alert.
                await verifySessionAfterSyncDeath()
            }
        }
    }

    private func startVerificationMonitors() {
        guard let verificationService else { return }
        verificationService.startMonitors(
            onRequest: { [weak self, weak verificationService] request in
                guard let self, let verificationService,
                      self.verificationService === verificationService else { return }
                self.pendingVerificationRequest = request
            },
            onActivity: { [weak self, weak verificationService] activity in
                guard let self, let verificationService,
                      self.verificationService === verificationService else { return }
                self.recordActivity(activity)
            },
            onVerificationChanged: { [weak self, weak verificationService] in
                guard let self, let verificationService,
                      self.verificationService === verificationService else { return }
                await self.refreshVerificationState()
            })
    }

    /// Subscribe to room-message notifications. Ends on cancellation.
    func notificationEvents() -> AsyncStream<RoomMessageNotification> {
        notificationDelivery.events()
    }

    /// Watch live sync deltas and fan out per-message notifications.
    ///
    /// The monitor subscribes before the live loop starts, and startup
    /// history arrives via `syncOnce` (which never emits deltas), so only
    /// new messages notify. Own messages, redactions, edits, and events
    /// already-notified event IDs are skipped. Sliding sync additionally
    /// supplies live IDs so historical room windows never notify; classic
    /// sync retains its timestamp watermark to avoid replaying old pages.
    private func startNotificationMonitor() {
        guard let client, notificationTask == nil else { return }
        notificationTask = Task {
            let stream = client.deltas()
            for await delta in stream {
                await handleSyncDelta(delta)
            }
        }
    }

    private func handleSyncDelta(_ delta: SyncDelta) async {
        let state = syncSignposter.beginInterval(
            "handleSyncDelta", id: syncSignposter.makeSignpostID(),
            "joined rooms \(delta.joined.count)")
        defer { syncSignposter.endInterval("handleSyncDelta", state) }
        syncStats.record(delta: delta)
        callService?.refreshActiveCall(changedRooms: delta.joined.keys)
        let ownUserId = client?.userId
        var ringRooms: [RoomId] = []
        for (roomId, joined) in delta.joined
        where RelayCallService.touchesCallState(joined, userId: ownUserId) {
            bumpCallState(roomId)
            ringRooms.append(roomId)
        }
        for roomId in Array(delta.invited.keys) + Array(delta.left.keys) {
            bumpCallState(roomId)
            ringRooms.append(roomId)
        }
        callService?.refreshStaleSupport()
        if !ringRooms.isEmpty {
            Task { await refreshRings(in: ringRooms) }
        }
        // The writer's change stream refreshes room snapshots; revisions
        // wake timelines independently of that work.
        for roomId in delta.joined.keys {
            let id = roomId.value
            if cachedRooms.contains(where: { $0.id == id }) {
                pendingJoinedRooms[id] = nil
                syncJoinedRoomIds.remove(id)
            } else {
                syncJoinedRoomIds.insert(id)
            }
        }
        for (roomId, joined) in delta.joined
        where pendingJoinedRoomHistoryBackfills.contains(roomId.value)
        {
            guard !joined.timeline.isEmpty || joined.prevBatch != nil else { continue }
            pendingJoinedRoomHistoryBackfills.remove(roomId.value)
            guard Self.shouldBackfillJoinedRoomHistory(
                    eventCount: joined.timeline.count,
                    hasPreviousBatch: joined.prevBatch != nil),
                  let prevBatch = joined.prevBatch
            else { continue }
            startJoinedRoomHistoryBackfill(roomId: roomId, from: prevBatch)
        }
        for roomId in delta.left.keys {
            pendingJoinedRooms[roomId.value] = nil
            syncJoinedRoomIds.remove(roomId.value)
            pendingRoomLeaves.observeSyncLeft(roomId.value)
        }
        pendingRoomLeaves.reconcile(joinedRoomIds: Set(cachedRooms.map(\.id)))
        await updateTyping(from: delta)
        guard let client, let myId = client.userId else { return }
        logMembershipTransitions(delta)
        await notificationDelivery.process(
            delta, localUser: myId, keywords: notificationKeywords,
            roomForId: { self.storedRoom($0) },
            effectiveMode: { await self.effectiveNotificationMode(for: $0) })
    }

    /// Refresh typing state from a delta's ephemeral events, reporting
    /// touched rooms so only they invalidate.
    private func updateTyping(from delta: SyncDelta) async {
        for roomId in await typingTracker.update(from: delta) {
            typingRevisions[roomId.value, default: 0] += 1
        }
    }

    /// Fetch one page before the first short joined sync window. The stored
    /// cursor remains available for ordinary, on-demand pagination afterwards.
    private func startJoinedRoomHistoryBackfill(roomId: RoomId, from cursor: BatchToken) {
        let roomKey = roomId.value
        guard joinedRoomHistoryBackfillTasks[roomKey] == nil,
              let client,
              let writer = storeWriter
        else { return }
        let messages = client.messages
        joinedRoomHistoryBackfillTasks[roomKey] = Task { [weak self] in
            guard let self else { return }
            defer { self.joinedRoomHistoryBackfillTasks[roomKey] = nil }
            do {
                let page = try await messages.paginate(
                    roomId, from: cursor, limit: Self.joinedRoomHistoryBackfillLimit)
                guard !Task.isCancelled else { return }
                try await writer.prependHistory(
                    page.chunk, roomId: roomId,
                    prevBatch: page.end.map { BatchToken($0) })
                guard !Task.isCancelled, self.storeWriter === writer else { return }
                self.roomRevisions[roomKey, default: 0] += 1
                self.scheduleRoomCacheUpdate(.rooms([roomId]))
            } catch {
                guard !Task.isCancelled else { return }
                RelayLog.timeline.debug(
                    "Joined-room history backfill failed room=\(roomKey, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    /// Users currently typing in a room, with stale entries filtered.
    /// Thin routing over the SDK tracker.
    func typingTrackerUsers(in roomId: RoomId) async -> [UserId] {
        await typingTracker.users(in: roomId)
    }

    /// Log own-membership transitions (invites, leaves) to the sync
    /// category. Deltas only flow from live sync — startup history arrives
    /// via `syncOnce`, which never emits them — so this never replays.
    private func logMembershipTransitions(_ delta: SyncDelta) {
        for roomId in delta.joined.keys { loggedInviteRoomIds.remove(roomId.value) }
        for (roomId, invite) in delta.invited {
            guard loggedInviteRoomIds.insert(roomId.value).inserted else { continue }
            let invitedName = roomDisplayName(for: roomId)
            RelayLog.sync.info(
                "Invited to \(invitedName, privacy: .private) from \(invite.inviter?.value ?? "?", privacy: .private(mask: .hash)) room=\(roomId.value, privacy: .private(mask: .hash))")
            recordActivity("Invited to \(invitedName)")
        }
        for roomId in delta.left.keys {
            guard loggedLeftRoomIds.insert(roomId.value).inserted else { continue }
            let leftName = roomDisplayName(for: roomId)
            RelayLog.sync.info(
                "Left \(leftName, privacy: .private) room=\(roomId.value, privacy: .private(mask: .hash))")
            recordActivity("Left \(leftName)")
        }
    }

    private func roomDisplayName(for roomId: RoomId) -> String {
        storedRoom(roomId)?.displayName ?? roomId.value
    }

    /// Stop MatrixKit's own sync loops. Cancelling the owning task alone does
    /// not: it only awaits the call that spawns them.
    private func stopSDKSync() async {
        guard let client else { return }
        await client.stopSync()
        await client.stopSlidingSync()
    }

    private func stopTasks() {
        syncController.stop()
        roomStore.stopRebuild()
        verificationService?.stop()
        notificationTask?.cancel()
        notificationTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        shareCacheWatchTask?.cancel()
        shareCacheWatchTask = nil
        shareCacheDebounceTask?.cancel()
        shareCacheDebounceTask = nil
        retentionTask?.cancel()
        retentionTask = nil
        keyFetch.stopAll()
    }

    // MARK: - Activity

    /// Reset per-session activity state (fresh login or restore).
    private func resetActivityState() {
        syncStats = SyncStats()
        recentActivity = []
        sessionStartedAt = Date()
    }

    /// Append a notable moment to the Activity window feed (capped at 10).
    private func recordActivity(_ text: String) {
        recentActivity.append(ActivityEntry(text: text))
        if recentActivity.count > 10 {
            recentActivity.removeFirst(recentActivity.count - 10)
        }
    }

    /// Compare `"v1.13"`-style spec versions numerically.
    private static func compareSpecVersion(_ left: String, _ right: String) -> ComparisonResult {
        func parts(_ string: String) -> [Int] {
            var text = string
            if text.hasPrefix("v") || text.hasPrefix("r") { text.removeFirst() }
            return text.split(separator: ".").compactMap { Int($0) }
        }
        let leftParts = parts(left), rightParts = parts(right)
        for (x, y) in zip(leftParts, rightParts) where x != y {
            return x < y ? .orderedAscending : .orderedDescending
        }
        if leftParts.count == rightParts.count { return .orderedSame }
        return leftParts.count < rightParts.count ? .orderedAscending : .orderedDescending
    }

    private func startNetworkMonitor() {
        syncController.startNetworkMonitor { [weak self] connected, interfacesChanged in
            guard let self else { return }
            isNetworkConnected = connected
            if !connected {
                RelayLog.sync.warning("Connectivity lost")
                recordActivity("Connectivity lost")
                if syncState == .running || syncState == .syncing {
                    syncState = .offline
                }
                syncController.cancelLoop()
            } else {
                if syncState == .offline {
                    RelayLog.sync.info("Connectivity restored")
                    recordActivity("Connectivity restored")
                    syncState = .running
                    scheduleSyncRestart(reason: "connectivity restored")
                } else if interfacesChanged {
                    RelayLog.sync.info("Network interfaces changed")
                    recordActivity("Network changed")
                    scheduleSyncRestart(reason: "network changed")
                }
                startSyncIfNeeded()
            }
        }
    }

    private func startWakeObserver() {
        syncController.startWakeObserver { [weak self] in
            guard let self else { return }
            RelayLog.sync.info("System woke")
            recordActivity("System woke")
            scheduleSyncRestart(reason: "system wake")
            // The keychain may have just become writable again.
            _ = await retryPendingSessionPersist()
        }
    }

    /// Restart sync once network events have been quiet for a few
    /// seconds. Wake and interface changes arrive in bursts while the
    /// network is still coming up; restarting on the first event would
    /// dial connections that die when the path settles.
    private func scheduleSyncRestart(reason: String) {
        syncController.scheduleRestart(reason: reason) { [weak self] reason in
            await self?.restartSync(reason: reason)
        }
    }

    /// Flush pooled connections and restart the sync loop. Sleep and
    /// network changes leave dead sockets that the pool keeps handing
    /// out, stalling long-polls and sends alike. The SDK resumes from
    /// its stored cursor.
    private func restartSync(reason: String) async {
        guard let client, !syncController.stopRequested, !remoteSignOutNoticed,
            isNetworkConnected, didFinishStartupSync
        else { return }
        guard syncController.beginRestart() else { return }
        defer { syncController.finishRestart() }
        RelayLog.sync.info("Restarting sync: \(reason, privacy: .public)")
        recordActivity("Sync restarted")
        syncController.cancelLoop()
        await stopSDKSync()
        await client.transport.resetConnections()
        syncController.markRestarted()
        startSyncLoop()
    }

    /// Persist the session, logging loudly on failure. A rotation that
    /// succeeds server-side but never reaches the keychain strands the
    /// next launch with a consumed refresh token, so these failures
    /// must never be silent — and never final: a failed persist stays
    /// pending (see `schedulePersistRetry`) until a retry lands.
    @discardableResult
    private func persistSessionLoudly(
        for client: MatrixClient, context: String, generation: UUID? = nil
    ) async -> Bool {
        do {
            try await sessionPersistence.persist(for: client, generation: generation)
            isSessionPersistPending = false
            return true
        } catch is CancellationError {
            return false
        } catch {
            RelayLog.session.error(
                "Session persist failed (\(context, privacy: .public)): \(error.localizedDescription, privacy: .private)")
            recordActivity("Session persist failed (\(context))")
            isSessionPersistPending = true
            schedulePersistRetry()
            return false
        }
    }

    /// Retry a pending session persist now (wake, screen unlock, or
    /// the periodic retry loop). Returns true when nothing is pending,
    /// so the retry loop can stop.
    private func retryPendingSessionPersist() async -> Bool {
        guard isSessionPersistPending, let client else {
            isSessionPersistPending = false
            return true
        }
        RelayLog.session.debug("Retrying pending session persist")
        // Pin the current generation so a retry racing a login or
        // logout transition cancels instead of writing a stale (or
        // just-deleted) session back over the keychain.
        return await persistSessionLoudly(
            for: client, context: "persist retry",
            generation: sessionPersistence.generation)
    }

    /// Keep retrying a failed session persist on a fixed cadence until
    /// one lands — typically once the keychain becomes writable again
    /// (Mac awake, screen unlocked). Self-terminates when the persist
    /// resolves or the client is gone, so `stopTasks()` deliberately
    /// leaves it alone: a pending persist must survive session-task
    /// teardowns (e.g. the remote-signout freeze).
    private func schedulePersistRetry() {
        guard persistRetryTask == nil else { return }
        persistRetryTask = Task { [weak self] in
            defer { self?.persistRetryTask = nil }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self else { return }
                if await self.retryPendingSessionPersist() { return }
            }
        }
    }

    // MARK: - Normalized store

    /// Open (creating) the per-user normalized store and wire it into
    /// the SDK: deltas persist through the writer, read markers heal
    /// through it, late-key decryption refreshes stored ciphertext, and
    /// space/search enrichment reads from it. The stored sync cursor
    /// makes the first sync incremental on relaunch.
    private func openStore(for client: MatrixClient) async {
        if await roomStore.open(
            for: client,
            onChange: { [weak self] changes in
                guard let self else { return }
                for roomId in changes.roomIds {
                    self.roomRevisions[roomId.value, default: 0] += 1
                }
                self.scheduleRoomCacheUpdate(
                    changes.requiresFullRefresh ? .full : .rooms(changes.roomIds))
            },
            isCurrent: { [weak self, weak client] in
                guard let self, let client else { return false }
                return self.client === client
            })
        {
            await typingTracker.setLocalUser(client.userId)
            if let reader = roomStore.reader, let writer = roomStore.writer {
                callService?.attachStore(reader: reader, writer: writer)
            }
        }
    }

    /// Schedule a room-index refresh from a persisted-change invalidation.
    /// Full snapshots are used for store attachment and cross-room changes;
    /// ordinary writes update only the affected room snapshots.
    @discardableResult
    private func scheduleRoomCacheUpdate(
        _ invalidation: RoomIndexInvalidation
    ) -> Task<Void, Never> {
        guard roomStore.container != nil else {
            if case .full = invalidation {
                cachedRooms = []
                pendingJoinedRooms = [:]
                syncJoinedRoomIds = []
                cachedInvitedRooms = []
                spaceChildIds = [:]
            }
            return Task {}
        }
        return roomStore.scheduleUpdate(invalidation) { [weak self] joined, invited, children in
            guard let self else { return }
            let joinedRoomIds = Set(joined.map(\.id))
            let syncedPendingIds = syncJoinedRoomIds.intersection(joinedRoomIds)
            for roomId in syncedPendingIds {
                pendingJoinedRooms[roomId] = nil
            }
            syncJoinedRoomIds.subtract(syncedPendingIds)
            cachedRooms = joined.sorted {
                Self.latestTimestamp(of: $0) > Self.latestTimestamp(of: $1)
            }
            pendingRoomLeaves.reconcile(joinedRoomIds: joinedRoomIds)
            cachedInvitedRooms = invited.sorted { $0.displayName < $1.displayName }
            spaceChildIds = children
        }
    }

    /// All room/space IDs contained in a space, transitively. Feeds
    /// hierarchy filters (room list, search): a room matches when any
    /// ancestor chain reaches the selected space, not just direct
    /// parents. Cycle-safe BFS; unjoined never-browsed branches are
    /// absent by construction (no local data — see `spaceChildIds`).
    func descendantRoomIds(of spaceId: RoomId) -> Set<String> {
        Set(
            SpacesClient.descendantIds(of: spaceId, children: spaceChildIds)
                .map(\.value))
    }

    /// The space ancestor chain of a room, in breadcrumb order
    /// (`[topmost ancestor, …, direct parent]`, excluding the room
    /// itself). Walks the live ``spaceChildIds`` graph, preferring a
    /// chain whose top is one of the joined top-level spaces the rail
    /// shows, so the bar matches the rail's expanded group. Empty when
    /// the room has no known ancestors.
    func ancestorChain(of spaceId: RoomId) -> [RoomId] {
        let roots = Set(spaces.filter(\.parentSpaceIds.isEmpty).map(\.roomId))
        return SpacesClient.ancestorPath(
            of: spaceId, children: spaceChildIds, rootedIn: roots)
    }

    /// Preserve the room-mapping API used by callers and tests.
    static nonisolated func relayRoom(
        row: SDRoom,
        members: [SDRoomMember],
        parentSpaceIds: Set<RoomId> = [],
        newestEventId: String? = nil,
        newestMessage: MessageEvent? = nil,
        localUser: UserId? = nil
    ) -> RelayRoom {
        RoomIndexBuilder.relayRoom(
            row: row, members: members, parentSpaceIds: parentSpaceIds,
            newestEventId: newestEventId, newestMessage: newestMessage,
            localUser: localUser)
    }

    /// Sort key for the room list: latest message timestamp, else the
    /// room's activity timestamp, else never.
    private static nonisolated func latestTimestamp(of room: RelayRoom) -> Date {
        room.latestMessage?.timestamp ?? .distantPast
    }

    /// Cached snapshot for a room, if known.
    func storedRoom(_ roomId: RoomId) -> RelayRoom? {
        rooms.first(where: { $0.roomId == roomId })
            ?? cachedInvitedRooms.first(where: { $0.roomId == roomId })
    }

    /// Member map for a room, preferring the rebuilt cache and falling back
    /// to a store query on the room-index actor.
    func roomMembersMap(roomId: RoomId) async -> [UserId: MemberContent] {
        if let cached = storedRoom(roomId) {
            return cached.memberDetails
        }
        return await roomStore.memberMap(roomId: roomId)
    }

    /// Member details and roles from the normalized store, built by the
    /// room-index actor rather than on the main actor.
    func roomMemberDetails(roomId: RoomId) async -> [RoomMemberDetails] {
        return await roomStore.memberDetails(roomId: roomId)
    }

    /// Refresh the full member list into the normalized store
    /// (`GET /rooms/{roomId}/members`).
    ///
    /// The store only learns members from sync state deltas, and the initial
    /// sync uses a lean filter with lazy-loaded members (only members in the
    /// timeline). This fetch fills in the remaining profiles in the store.
    /// Results are throttled to one fetch per room every 5 minutes unless
    /// `force` is set.
    func refreshRoomMembers(roomId: RoomId, force: Bool = false) async {
        if !force, let last = fullMembersRefreshAt[roomId.value],
           Date().timeIntervalSince(last) < 300 {
            return
        }
        guard let client,
              (try? await client.rooms.members(roomId)) != nil
        else { return }
        fullMembersRefreshAt[roomId.value] = Date()
        await scheduleRoomCacheUpdate(.rooms([roomId])).value
    }

    /// Live-window payload for a room, fetched independently of the
    /// room-list snapshot rebuild.
    func timelinePayload(roomId: RoomId, limit: Int) async -> TimelinePayload {
        await roomStore.timelinePayload(roomId: roomId, limit: limit)
    }

    /// Store-backed payload centered on one anchor event. Returns nil when the
    /// anchor is not available in local SwiftData.
    func timelinePayloadAround(
        roomId: RoomId,
        anchorEventId: String,
        olderLimit: Int,
        newerLimit: Int
    ) async -> TimelinePayload? {
        await roomStore.timelinePayloadAround(
            roomId: roomId,
            anchorEventId: anchorEventId,
            olderLimit: olderLimit,
            newerLimit: newerLimit)
    }

    /// Persist context or forward-page events without changing the room's
    /// backward-history cursor.
    func insertTimelineHistory(_ events: [MessageEvent], roomId: RoomId) async {
        guard !events.isEmpty, let writer = storeWriter else { return }
        do {
            try await writer.insertHistory(events, roomId: roomId)
            await scheduleRoomCacheUpdate(.rooms([roomId])).value
            bumpRevision(roomId)
        } catch {
            RelayLog.timeline.debug(
                "Timeline context insert failed room=\(roomId.value, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Persist an older history page and adopt its backward cursor.
    func prependTimelineHistory(
        _ events: [MessageEvent], roomId: RoomId, prevBatch: BatchToken?
    ) async {
        guard let writer = storeWriter else { return }
        do {
            try await writer.prependHistory(events, roomId: roomId, prevBatch: prevBatch)
            await scheduleRoomCacheUpdate(.rooms([roomId])).value
            bumpRevision(roomId)
        } catch {
            RelayLog.timeline.debug(
                "Timeline history insert failed room=\(roomId.value, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Marker and pagination-cursor columns for a room, fetched off the
    /// main actor. For detached windows that don't need the event window.
    func markerSummary(roomId: RoomId) async -> (
        firstUnreadEventId: String?, prevBatch: String?, historyGapEventId: String?
    ) {
        await roomStore.markerSummary(roomId: roomId)
    }

    /// Heal a missing room avatar with a direct state fetch, adopting
    /// the URL into the store. Returns whether an avatar was adopted.
    /// DMs are skipped by the caller (they present a member avatar).
    private func healMissingAvatar(roomId: RoomId) async -> Bool {
        guard let client, let writer = storeWriter else { return false }
        guard let content = try? await client.roomState.getStateEvent(
            roomId, type: "m.room.avatar"),
            let urlString = content["url"]?.stringValue,
            let url = try? MXCURI(urlString)
        else { return false }
        try? await writer.adoptAvatarURL(url, roomId: roomId)
        scheduleRoomCacheUpdate(.rooms([roomId]))
        return true
    }

    /// Clear the store and cached rooms, staying logged in. The next
    /// sync rebuilds everything from scratch.
    private func resetStore(for client: MatrixClient) async {
        guard let userId = client.userId,
               MatrixStore.databaseURL(for: userId) != nil else { return }
        roomStore.reset(userId: userId)
        callService?.detachStore()
        await typingTracker.setLocalUser(nil)
        guard self.client === client else { return }
        imagePackRefreshedRooms = []
        cachedRooms = []
        pendingRoomLeaves.reset()
        pendingJoinedRooms = [:]
        syncJoinedRoomIds = []
        cachedInvitedRooms = []
        roomRevisions = [:]
        typingRevisions = [:]
        callStateRevisions = [:]
        activeRings = [:]
        declinedRingIds = []
        ringExpiryTask?.cancel()
        spaceChildIds = [:]
    }

    /// Land any still-pending session persist before the process goes
    /// away — a rotation whose keychain write failed may not have been
    /// retried yet. Best-effort, like the crypto flush below.
    private func persistSessionAtTermination() async {
        guard let client else { return }
        await persistSessionLoudly(for: client, context: "terminate")
    }

    /// Settle any debounced crypto-state writes immediately.
    /// Best-effort durability for paths where the debounce loss
    /// window is unacceptable (e.g. app termination). No-op when
    /// logged out.
    func flushCryptoState() async {
        guard let client else { return }
        await client.olm.flushCryptoState()
        await client.roomCrypto.flushCryptoState()
    }
}
