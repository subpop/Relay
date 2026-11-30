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
import CryptoKit
import Foundation
import MatrixKit
import MatrixKitCrypto
import MatrixKitSwiftData
import MatrixRTC
import Network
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
        /// The sender's display name, if known.
        let authorName: String?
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

    /// Persisted session blob.
    private struct StoredSession: Codable {
        var homeserver: String
        var userId: String
        var deviceId: String
        var accessToken: String
        var refreshToken: String?
        var oidcClientId: String?
        var oidcTokenEndpoint: String?
        /// Absolute access-token expiry, so the first post-restore
        /// refresh schedules from the token's real remaining lifetime
        /// instead of the default cadence. Absent in blobs persisted
        /// before this field existed.
        var expiresAt: Date?
    }

    private static let sessionService = "session"
    private static let sessionAccount = "matrix-session"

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

    /// Room IDs whose leave requests are still in flight.
    private(set) var leavingRoomIds: Set<String> = []

    /// Set when the homeserver rejects our access token (`M_UNKNOWN_TOKEN`),
    /// meaning the session was signed out remotely (e.g. from the
    /// homeserver's session management page). Drives the blocking
    /// "Session Signed Out" alert in `ContentView`. Cleared on the next
    /// login or logout.
    var remoteSignOutNoticed = false

    /// Cached highlight keywords from push rules (fed to timelines).
    var notificationKeywords: [String] = []

    /// Joined rooms, including accepted joins not yet present in sync storage.
    var rooms: [RelayRoom] {
        guard !pendingJoinedRooms.isEmpty else { return cachedRooms }
        let cachedRoomIds = Set(cachedRooms.map(\.id))
        let pendingOnly = pendingJoinedRooms.values.filter {
            !cachedRoomIds.contains($0.id)
        }
        return Array(pendingOnly) + cachedRooms.map(mergedPendingJoin)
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
    var isUsingSlidingSync: Bool { usingSlidingSync }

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
    /// Normalized store container for the active session. Owned here
    /// (not by MatrixKit): the writer persists sync deltas into it and
    /// every read below opens short-lived contexts against it.
    private var storeContainer: ModelContainer?
    /// Incremental write path for sync deltas (also a marker healer and
    /// ciphertext store for the SDK).
    var storeWriter: MatrixStoreWriter?
    /// Fetch-based reads over the normalized store.
    var storeReader: MatrixStoreReader?
    /// Timeline reads run separately from room-list snapshot rebuilds.
    private var timelinePayloadReader: TimelinePayloadReader?
    /// Rooms whose stored image packs were reconciled with server state this session.
    @ObservationIgnored private var imagePackRefreshedRooms: Set<RoomId> = []
    /// Store-backed room snapshots driving the room list and cached
    /// room presentation. Rebuilt off the main thread after each sync
    /// delta (see `scheduleRoomCacheRebuild()`); `@Observable`
    /// invalidation refreshes readers when it is reassigned.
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
    /// Background builder for the cached room snapshots. Recreated per
    /// session in `openStore(for:)`.
    private var roomIndex: RoomIndexBuilder?
    /// Store-backed room sends (echoes, encryption dispatch, reactions,
    /// edits, redacts, pins, markers). Recreated per session in
    /// `openStore(for:)`; nil when logged out.
    var messageSender: MessageSender?
    /// Typing state folded from sync ephemeral. Fed by the delta
    /// monitor; revision bumps wake timelines without re-rendering.
    private let typingTracker = TypingTracker()
    /// Coalesced rebuild driver: at most one background rebuild runs at
    /// a time; requests landing mid-rebuild run once more afterwards.
    private var roomRebuildTask: Task<Void, Never>?
    /// Set when a rebuild was requested while one is in flight.
    private var roomRebuildRequested = false
    /// Per-room revision counters, bumped for every room touched by a
    /// sync delta. Timelines observe their room's entry to refresh.
    var roomRevisions: [String: UInt64] = [:]
    /// Typing revision counters, bumped for rooms with typing-ephemeral
    /// traffic. Observed separately from `roomRevisions` so typing
    /// storms don't trigger full timeline re-renders.
    var typingRevisions: [String: UInt64] = [:]
    /// Secret storage for the session blob and crypto material.
    /// Injected so tests can substitute an ephemeral store: the
    /// default live keychain is shared with the running app, and a
    /// test calling `logout()` would otherwise wipe the real session.
    private let keychain: any KeyStore
    private var sessionPersistenceGeneration = UUID()
    /// Tail of the serialized keychain saves (see `persistSession`).
    private var lastPersist: Task<Void, any Error>?
    /// True when the newest session persist failed and still owes the
    /// keychain a write (see `schedulePersistRetry`).
    private var isSessionPersistPending = false
    /// Periodic retry loop for a failed session persist. Deliberately
    /// not cancelled by `stopTasks()`: a pending persist must survive
    /// session-task teardowns and self-terminates once it resolves.
    private var persistRetryTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    /// Watchdog for silent sync-loop death (see `startSyncWatchLoop`).
    private var syncWatchTask: Task<Void, Never>?
    /// True while a stop/restart we initiated is in flight, so the sync
    /// liveness watcher doesn't mistake our own teardown for a dead session.
    private var syncStopRequested = false
    /// Which loop `startSyncLoop` started last (sliding vs. classic),
    /// so preference changes can restart only on a real mode switch.
    private var usingSlidingSync = false
    private var verificationTask: Task<Void, Never>?
    private var secretsTask: Task<Void, Never>?
    private var notificationTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    /// Watches the room list for the share-extension room cache.
    private var shareCacheWatchTask: Task<Void, Never>?
    /// Debounces share-cache writes during sync bursts.
    private var shareCacheDebounceTask: Task<Void, Never>?
    /// Runs the rolling message-retention trim on a daily cadence.
    private var retentionTask: Task<Void, Never>?
    /// Live `notificationEvents()` subscribers.
    private var notificationContinuations: [AsyncStream<RoomMessageNotification>.Continuation] = []
    /// Newest notified event timestamp (ms) per room ID. Dedupes sync
    /// replays (e.g. limited-timeline gaps after reconnects).
    private var notifiedEventIds: Set<String> = []
    private var openRoomSubscriptions: Set<RoomId> = []
    private var lastNotifiedEventTimestamp: [String: Int] = [:]
    /// Pending invites already logged. The server repeats invites in every
    /// sync until resolved; without this each would log once per sync.
    private var loggedInviteRoomIds: Set<String> = []
    /// Left rooms already recorded in the activity feed (same repeat issue).
    private var loggedLeftRoomIds: Set<String> = []
    /// Last full `/members` refresh per room, throttling mention-list
    /// refetches so timeline event bursts don't hammer the server.
    private var fullMembersRefreshAt: [String: Date] = [:]
    private let avatarCache = NSCache<NSString, NSImage>()
    private let intentDonation = IntentDonationService()
    private var monitor: NWPathMonitor?
    /// Observes system wake notifications.
    private var wakeTask: Task<Void, Never>?
    /// Pending debounced `restartSync`; replaced by each new trigger.
    private var syncRestartTask: Task<Void, Never>?
    /// Interface names of the last network path, to spot a switch
    /// (e.g. Wi-Fi to Ethernet) that leaves connections bound to the old
    /// interface dead while the path stays satisfied.
    private var lastPathInterfaces: [String]?
    /// Guards `restartSync` against overlapping with itself and with the
    /// liveness watchdog while the loop is briefly stopped.
    private var isRestartingSync = false
    /// When sync was last restarted; the stall check measures from here
    /// so a fresh loop gets its full window to deliver a first delta.
    private var lastSyncRestartAt: Date?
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

    init(keychain: any KeyStore = KeychainKeyStore()) {
        self.keychain = keychain
        avatarCache.countLimit = 500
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
        let generation = UUID()
        sessionPersistenceGeneration = generation
        let sessionKey = KeyStoreKey(
            service: Self.sessionService, account: Self.sessionAccount)
        let data: Data?
        do {
            data = try await keychain.load(sessionKey)
        } catch {
            RelayLog.session.error(
                "Saved session unreadable (keychain load failed); staying logged out: \(error.localizedDescription, privacy: .private)")
            authState = .loggedOut
            return
        }
        guard let data else {
            RelayLog.session.info("No saved session in keychain")
            authState = .loggedOut
            return
        }
        guard
            let stored = try? JSONDecoder().decode(StoredSession.self, from: data),
            let homeserver = URL(string: stored.homeserver)
        else {
            RelayLog.session.error("Saved session present but undecodable; staying logged out")
            authState = .loggedOut
            return
        }
        RelayLog.session.debug(
            "Session loaded refreshToken=\(Self.fingerprint(of: stored.refreshToken), privacy: .public)")
        let deviceId = DeviceId(stored.deviceId)
        let client = await MatrixClient.restore(
            homeserver: homeserver,
            userId: UserId(unchecked: stored.userId),
            deviceId: deviceId,
            accessToken: stored.accessToken,
            refreshToken: stored.refreshToken,
            oidcClientId: stored.oidcClientId,
            oidcTokenEndpoint: stored.oidcTokenEndpoint,
            expiresAt: stored.expiresAt,
            keystore: keychain)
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
        await adopt(client: client, userId: client.userId?.value ?? stored.userId)
    }

    /// Log in with username and password.
    func login(username: String, password: String, homeserver: String) async {
        let generation = UUID()
        sessionPersistenceGeneration = generation
        authState = .loggingIn
        do {
            let url = try homeserverURL(homeserver)
            let client = try await MatrixClient.login(
                homeserver: url,
                user: username,
                password: password,
                deviceDisplayName: "Relay (macOS)",
                keystore: keychain)
            await installTokenRefresher(on: client, generation: generation)
            guard let userId = client.userId?.value else {
                authState = .error("Sign in succeeded without a user ID.")
                return
            }
            try await persistSession(for: client, generation: generation)
            RelayLog.session.info("Signed in as \(userId, privacy: .private(mask: .hash))")
            await adopt(client: client, userId: userId)
        } catch {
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
        let generation = UUID()
        sessionPersistenceGeneration = generation
        let url = try homeserverURL(homeserver)
        let pending = try await MatrixClient.prepareOIDCBrowserLogin(
            homeserver: url, clientName: "Relay",
            clientURI: "https://subpop.github.io/Relay",
            logoURI: "https://subpop.github.io/Relay/logo-256.png",
            redirectURI: "io.github.subpop.relay:/")
        let callback = try await openURL(pending.authorizationURL)
        guard
            let components = URLComponents(url: callback, resolvingAgainstBaseURL: false),
            let code = components.queryItems?.first(where: { $0.name == "code" })?.value,
            let state = components.queryItems?.first(where: { $0.name == "state" })?.value
        else {
            throw RelayError.oauthInvalidURL
        }
        let client = try await MatrixClient.completeOIDCBrowserLogin(
            pending, code: code, state: state, keystore: keychain)
        await installTokenRefresher(on: client, generation: generation)
        guard let userId = client.userId?.value else {
            throw RelayError.oauthInvalidURL
        }
        try await persistSession(for: client, generation: generation)
        await adopt(client: client, userId: userId)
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
        sessionPersistenceGeneration = UUID()
        stopTasks()
        let client = self.client
        let userId = client?.userId
        self.client = nil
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
        notifiedEventIds = []
        lastNotifiedEventTimestamp = [:]
        syncStats = SyncStats()
        recentActivity = []
        sessionStartedAt = nil
        notificationModeCache = [:]
        leavingRoomIds = []
        notificationKeywords = []
        cachedRooms = []
        pendingJoinedRooms = [:]
        syncJoinedRoomIds = []
        cachedInvitedRooms = []
        roomRevisions = [:]
        typingRevisions = [:]
        pendingJoinedRoomHistoryBackfills = []
        for task in joinedRoomHistoryBackfillTasks.values {
            task.cancel()
        }
        joinedRoomHistoryBackfillTasks = [:]
        await typingTracker.setLocalUser(nil)
        spaceChildIds = [:]
        roomIndex = nil
        timelinePayloadReader = nil
        messageSender = nil
        storeContainer = nil
        storeWriter = nil
        storeReader = nil
        imagePackRefreshedRooms = []
        if let userId,
           let file = MatrixStore.databaseURL(for: userId)
        {
            MatrixStore.removeStoreFiles(file: file)
        }
        UserDefaults.standard.removeObject(forKey: "selectedRoomId")
        RelayLog.session.info("Signed out (reason: \(reason, privacy: .public))")
        if let client {
            // Wipe first: `logout()` clears the user ID the wipe needs.
            await client.deleteLocalCryptoMaterial()
            try? await client.logout()
        }
        try? await keychain.delete(KeyStoreKey(
            service: Self.sessionService, account: Self.sessionAccount))
    }

    /// Clear cached data and resync, staying logged in.
    func clearLocalData() async {
        guard let client, client.userId != nil else { return }
        syncTask?.cancel()
        didFinishStartupSync = false
        await stopSDKSync()
        await client.clearDeltaSinks()
        client.setMarkerHealer(nil)
        client.setCiphertextStore(nil)
        await client.setRoomStateProvider(nil)
        await resetStore()
        await openStore(for: client)
        syncState = .syncing
        do {
            try await initialSyncRoundTrip()
            await scheduleRoomCacheRebuild().value
            syncState = .running
            await refreshNotificationModes()
            didFinishStartupSync = true
            startSyncLoop()
        } catch {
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
            client != nil, syncTask == nil, isNetworkConnected,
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
        guard usingSlidingSync, let client else { return }
        await client.slidingSync.subscribe(
            roomId,
            requiredState: SlidingSyncClient.defaultLists["main"]?.requiredState,
            timelineLimit: 50)
    }

    func unsubscribeFromOpenRoom(_ roomId: RoomId) async {
        openRoomSubscriptions.remove(roomId)
        guard usingSlidingSync, let client else { return }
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
            if usingSlidingSync {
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

    /// Leave a room.
    func leaveRoom(id: String) async throws {
        guard let client else { return }
        leavingRoomIds.insert(id)
        defer { leavingRoomIds.remove(id) }
        try await client.rooms.leave(RoomId(unchecked: id))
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
            await scheduleRoomCacheRebuild().value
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

    /// Download and decrypt an encrypted file, or nil on failure. Only the
    /// encrypted bytes are cached; decryption happens on every call.
    func downloadDecryptedMedia(file: EncryptedFile) async -> Data? {
        await decryptedMedia(file, cacheKey: file.url)
    }

    /// Fetch an encrypted file's ciphertext (from the disk cache when
    /// present) and decrypt it in memory. A cached entry that no longer
    /// decrypts falls through to a fresh download.
    private func decryptedMedia(_ file: EncryptedFile, cacheKey: String) async -> Data? {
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

    /// Deduplicated debug logging for media failures (scrolling would
    /// otherwise spam one entry per row appearance).
    private var loggedMediaFailures = Set<String>()

    /// Newest event ID already marked read per room (plus whether the
    /// *public* room receipt was sent), so repeat triggers without new
    /// messages post nothing. Recorded only on success so failed marks
    /// stay retryable.
    private var lastMarkedRead: [String: (eventId: String, sentReceipt: Bool)] = [:]

    /// Newest event ID successfully marked read per room. Sync can lag a
    /// read send by a round-trip, so display sites clear badges locally
    /// until a newer event arrives.
    private var optimisticReadMarkers: [String: String] = [:]

    private func logMediaFailure(_ operation: String, mxcURL: String, error: Error) {
        let key = "\(operation):\(mxcURL)"
        guard !loggedMediaFailures.contains(key) else { return }
        loggedMediaFailures.insert(key)
        Task {
            RelayLog.media.debug(
                "Media \(operation, privacy: .public) failed for \(mxcURL, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Download the full bytes for a timeline attachment, decrypting when
    /// the event carries an encrypted file reference.
    func mediaBytes(_ download: MediaFileHelper.Download) async -> Data? {
        if let encrypted = download.encryptedFile {
            return await downloadDecryptedMedia(file: encrypted)
        }
        return await downloadMedia(mxcURL: download.mxcURL)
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
        let cacheKey = "\(download.mxcURL)_thumb_\(width)x\(height)"
        if let encrypted = download.encryptedThumbnail {
            if let decrypted = await decryptedMedia(encrypted, cacheKey: cacheKey) {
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
        return await mediaBytes(download)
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
        let key = "\(mxcURL)-\(Int(size))" as NSString
        if let cached = avatarCache.object(forKey: key) {
            return cached
        }
        // Disk keys embed the requested pixel size, so probe the exact
        // key first, then other cached sizes largest-first: a downscaled
        // larger thumbnail beats initials whenever the server copy is gone.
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
        guard let data = await downloadMedia(mxcURL: mxcURL),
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

    /// Thumbnail pixel sizes to probe, exact size first then
    /// largest-first fallbacks.
    private static func thumbnailProbeSizes(px: UInt64) -> [UInt64] {
        [px]
            + [320, 256, 192, 160, 144, 128, 120, 96, 80, 72, 64, 56, 48, 32]
            .filter { $0 != px }
    }

    /// Avatar bytes for the share-extension room cache, read straight
    /// from the media disk cache without decoding. The sweep runs on
    /// every room-list change, so routing through `avatarThumbnail`
    /// would inflate every avatar into an NSImage (plus an uncompressed
    /// TIFF) on each pass. Only a disk miss falls back to the download
    /// path, which repopulates the disk cache for later sweeps.
    private func shareCacheAvatarData(mxcURL: String, size: CGFloat) async -> Data? {
        let px = UInt64(size * 2)
        for probe in Self.thumbnailProbeSizes(px: px) {
            if let data = await MediaDiskCache.shared.read(
                key: "\(mxcURL)_\(probe)")
            {
                return data
            }
        }
        guard let image = await avatarThumbnail(mxcURL: mxcURL, size: size) else {
            return nil
        }
        return image.tiffRepresentation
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

    // MARK: - Encryption Bootstrap

    /// Publish this session's device keys and one-time keys.
    ///
    /// Restores the persisted device identity (or generates and stores a
    /// fresh one), uploads the device keys (`/keys/upload`), then brings
    /// up Olm key exchange on the same identity. Mirrors the `mx` CLI's
    /// `ensureDeviceIdentity` startup sequence. Throws so callers can
    /// decide how to surface failures; without it, peers cannot resolve
    /// this device's keys and verification requests go unanswered.
    static func bootstrapEncryption(
        on client: MatrixClient, keystore: (any KeyStore)? = nil
    ) async throws {
        guard let userId = client.userId, let deviceId = client.deviceId
        else {
            throw RelayError.sessionsFailed(
                "Encryption bootstrap: missing session.")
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

    // MARK: - Verification

    /// Refresh cross-signing verification state.
    func refreshVerificationState() async {
        guard let client else { return }
        await client.refreshVerificationState()
        isSessionVerified = client.isSessionVerified
        hasCheckedVerificationState = client.hasCheckedVerificationState
    }

    /// Key backup and account recovery status.
    func encryptionStatus() async -> EncryptionStatus {
        guard let client else { return EncryptionStatus() }
        return await client.encryptionStatus()
    }

    /// Verified/unverified counts for this account's other sessions.
    /// Nil when logged out or the key query fails.
    func otherDeviceVerificationCounts() async -> (verified: Int, unverified: Int)? {
        guard let client, let userId = client.userId, let ownDevice = client.deviceId else {
            return nil
        }
        guard let queried = try? await client.keys.queryKeys(users: [userId]),
            let devices = queried.deviceKeys[userId.value]
        else {
            return nil
        }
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
        guard let client else { return }
        try? await client.verifications.declineRequest(
            MatrixKit.IncomingVerificationRequest(
                transactionId: request.flowId,
                sender: UserId(unchecked: request.senderId),
                deviceId: request.deviceId))
    }

    /// The shared verification monitor, for driving SAS flows.
    func verificationMonitor() async -> VerificationMonitor? {
        client?.verifications
    }

    /// Start verifying a peer device (requester role).
    func requestVerification(userId: String, deviceId: String?) async throws -> VerificationSession {
        guard let client else { throw RelayError.notLoggedIn }
        return try await client.verifications.requestVerification(
            userId: UserId(unchecked: userId), deviceId: deviceId)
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
        guard let client else { throw RelayError.notLoggedIn }
        let session = try await client.verifications.acceptRequest(
            MatrixKit.IncomingVerificationRequest(
                transactionId: request.flowId,
                sender: UserId(unchecked: request.senderId),
                deviceId: request.deviceId))
        pendingVerificationRequest = nil
        return session
    }

    /// MAC our keys after the user approves an SAS match: this device's
    /// ed25519 key plus the cross-signing master key when available. The
    /// monitor drives the rest of the flow (done) itself.
    func confirmVerification(_ session: VerificationSession) async throws {
        guard let client else { throw RelayError.notLoggedIn }
        try await client.verifications.confirm(session)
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
        guard let client else { throw RelayError.notLoggedIn }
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
        _ = try await client.secrets.requestSecrets(
            from: userId, deviceId: peerDevice)
        RelayLog.session.info(
            "Requested cross-signing secrets: approve key sharing on \(peerDevice ?? "your other device", privacy: .private(mask: .hash))")
        return .waitingForKeyShare
    }

    /// Recover 4S secrets with an `Es...` recovery key: unlocks secret
    /// storage and imports the cross-signing private keys. Returns the
    /// outcome, whose backup key feeds the separate `restoreKeyBackup`
    /// step.
    func recover(
        withRecoveryKey key: String,
        progress: (@Sendable (KeyFetchProgress) async -> Void)? = nil
    ) async throws -> RecoveryOutcome {
        guard let client else { throw RelayError.notLoggedIn }
        return try await client.recover(withRecoveryKey: key, progress: progress)
    }

    /// Recover 4S secrets with the account passphrase. CPU-heavy by
    /// design (PBKDF2 key derivation); prefer a detached task.
    func recover(
        withPassphrase passphrase: String,
        progress: (@Sendable (KeyFetchProgress) async -> Void)? = nil
    ) async throws -> RecoveryOutcome {
        guard let client else { throw RelayError.notLoggedIn }
        return try await client.recover(withPassphrase: passphrase, progress: progress)
    }

    /// Download and import every backed-up megolm session. Separate
    /// from recovery — restores are large and belong behind their own
    /// progress UI. Returns the number of sessions imported.
    func restoreKeyBackup(
        privateKey: Data,
        progress: (@Sendable (KeyFetchProgress) async -> Void)? = nil
    ) async throws -> Int {
        guard let client else { throw RelayError.notLoggedIn }
        return try await client.restoreKeyBackup(privateKey: privateKey, progress: progress)
    }

    /// Fires when incoming secret halves finish the set.
    func secretShareEvents() async -> AsyncStream<SecretShareEvent>? {
        guard let client else { return nil }
        return await client.secrets.events()
    }

    /// Ask a verified peer device for the key-backup private key
    /// (post-verification restore offer). The answer arrives through
    /// `secretShareEvents()` as `SecretShareEvent.backupKeyReceived`.
    /// Pass nil to ask all devices. Only peers holding the key answer.
    @discardableResult
    func requestBackupKey(from deviceId: String?) async throws -> String {
        guard let client, let userId = client.userId else {
            throw RelayError.notLoggedIn
        }
        return try await client.requestBackupKey(
            from: userId, deviceId: deviceId)
    }

    /// This device's standing with the account's key backup, or nil when
    /// logged out or the server cannot be reached.
    func keyBackupStatus() async -> KeyBackupStatus? {
        guard let client else { return nil }
        return try? await client.keyBackupStatus()
    }

    /// Create the account's first key backup, with the recovery key to
    /// show the user. Throws when the account already has a backup.
    func setUpKeyBackup() async throws -> NewKeyBackup {
        guard let client else { throw RelayError.notLoggedIn }
        return try await client.setUpKeyBackup()
    }

    /// Upload every pending message key to the key backup now. Reports a
    /// failure to the user and returns nil; otherwise returns the
    /// resulting status.
    func backUpKeysNow() async -> KeyBackupStatus? {
        guard let client else { return nil }
        do {
            return try await client.backUpKeysNow()
        } catch {
            errorReporter.report(.keyBackupUploadFailed(error.localizedDescription))
            return nil
        }
    }

    /// The key-backup key held on this device, when it belongs to the
    /// account's current backup. A key left over from a backup that was
    /// since replaced decrypts nothing, so it reads as absent.
    func storedBackupKey() async -> Data? {
        guard
            let client, let key = await client.secrets.backupKey(),
            let info = try? await client.backup.backupInfo(),
            info.accepts(privateKey: key)
        else { return nil }
        return key
    }

    /// Restore the key backup in the background via ``keyFetch``, with
    /// the key held on this device or, failing that, one asked of every
    /// peer device. Used by Settings; the verification sheet hands keys
    /// it already holds to the coordinator directly.
    func startBackupRestore() {
        guard !keyFetch.isRestoring else { return }
        Task {
            guard await encryptionStatus().backupEnabled else {
                errorReporter.report(.keyBackupRestoreFailed(
                    "Key backup is not enabled for this account."))
                return
            }
            if let key = await storedBackupKey() {
                keyFetch.startBackupRestore(
                    title: "Restoring message history", backupKey: key)
                return
            }
            guard (try? await requestBackupKey(from: nil)) != nil else {
                errorReporter.report(.keyBackupRestoreFailed(
                    "No device answered the backup key request."))
                return
            }
            guard let stream = await secretShareEvents() else { return }
            let key = await withTaskGroup(of: Data?.self) { group in
                group.addTask {
                    for await event in stream {
                        if case .backupKeyReceived(let key) = event {
                            return key
                        }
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
            guard let key else {
                errorReporter.report(.keyBackupRestoreFailed(
                    "No device answered the backup key request."))
                return
            }
            keyFetch.startBackupRestore(
                title: "Restoring message history", backupKey: key)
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

    /// Joins the MatrixRTC call in `roomId` and returns a LiveKit-backed
    /// view model for it.
    ///
    /// Publishes our `m.call.member` state event and mints SFU credentials
    /// before returning; the caller drives `connect(url:token:sfuServiceURL:)`
    /// with the credentials from the join. Membership failures propagate to
    /// the caller — most commonly M_FORBIDDEN when the room's power levels
    /// don't let ordinary members send `m.call.member` (Relay-created rooms
    /// set the override at creation).
    func prepareCall(roomId: String) async throws -> CallViewModel {
        guard let client else { throw RelayError.notLoggedIn }
        let matrixRoomId = RoomId(unchecked: roomId)
        let session = RTCCallSession(client: client)
        let joined: JoinedCall
        do {
            joined = try await session.join(roomId: matrixRoomId)
        } catch {
            RelayLog.calls.error(
                "Call join failed room=\(roomId, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            throw error
        }
        guard let userId = client.userId else { throw RelayError.notLoggedIn }
        let deviceId = await client.session.deviceId
        let isEncrypted = storedRoom(matrixRoomId)?.isEncrypted ?? false
        return CallViewModel(
            session: session,
            joined: joined,
            roomId: roomId,
            isRoomEncrypted: isEncrypted,
            localUserId: userId.value,
            localDeviceId: deviceId.value)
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
            await scheduleRoomCacheRebuild().value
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
        if usingSlidingSync {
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
        guard let client else { throw RelayError.notLoggedIn }
        var request = CreateRoomRequest(
            visibility: isPublic ? .public : .private,
            name: name, topic: topic)
        var initialState: [InitialStateEvent] = []
        if let avatarData, let avatarMimeType {
            let mxc = try await client.media.upload(avatarData, mimeType: avatarMimeType)
            initialState.append(InitialStateEvent(
                type: "m.room.avatar",
                content: ["url": .string(mxc.value)]))
        }
        if isDirect {
            request.isDirect = true
        }
        if let address, isPublic {
            request.roomAliasName = address
        }
        if isSpace {
            request.creationContent = ["type": .string("m.space")]
            if parentSpaceId != nil, let via = localServerName {
                initialState.append(InitialStateEvent(
                    type: "m.space.parent",
                    content: [
                        "canonical": .bool(true),
                        "via": .array([.string(via)]),
                    ]))
            }
        } else if isEncrypted {
            initialState.append(InitialStateEvent(
                type: "m.room.encryption",
                content: ["algorithm": .string("m.megolm.v1.aes-sha2")]))
        }
        if !initialState.isEmpty {
            request.initialState = initialState
        }
        if !isSpace {
            // Let ordinary members publish `m.call.member` state so anyone
            // can join a call. Without this the event defaults to
            // `state_default` (50) and joins fail with M_FORBIDDEN.
            request.powerLevelContentOverride = [
                "events": .object(["org.matrix.msc3401.call.member": .int(0)])
            ]
        }
        let roomId = try await client.createRoom(request)
        // Spec creator behavior: record the room in our own `m.direct`.
        // Best effort (creation is not idempotent, so a bookkeeping
        // failure must not fail the call).
        if isDirect, let userId = client.userId {
            do {
                try await client.accountData.setDirectRoom(
                    roomId, for: userId, isDirect: true)
            } catch {
                RelayLog.messaging.warning(
                    "m.direct record failed for \(roomId.value, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            }
        }
        return roomId.value
    }

    /// Open or create a direct-message room with a user.
    ///
    /// Returns the ID of an existing joined DM whose members are exactly
    /// this user and the local user. Otherwise creates a new private,
    /// encrypted DM room, invites the user, and records the room in our
    /// own `m.direct` (best effort, like ``createRoom(isDirect:)``).
    func createDirectMessage(userId: String) async throws -> String {
        guard let client else { throw RelayError.notLoggedIn }
        let peerId = UserId(unchecked: userId)
        if let selfId = client.userId {
            let expected: Set<UserId> = [selfId, peerId]
            if let existing = rooms.first(where: { room in
                guard room.membership == .join, room.presentsAsDirect else { return false }
                let joined = Set(room.memberDetails.filter { $0.value.membership == .join }.keys)
                return joined == expected
            }) {
                return existing.roomId.value
            }
        }
        var request = CreateRoomRequest(
            visibility: .private,
            invite: [peerId],
            preset: .trustedPrivateChat,
            isDirect: true)
        request.initialState = [
            InitialStateEvent(
                type: "m.room.encryption",
                content: ["algorithm": .string("m.megolm.v1.aes-sha2")])
        ]
        // Let ordinary members publish `m.call.member` state so anyone
        // can join a call (mirrors ``createRoom``).
        request.powerLevelContentOverride = [
            "events": .object(["org.matrix.msc3401.call.member": .int(0)])
        ]
        let roomId = try await client.createRoom(request)
        if let selfId = client.userId {
            do {
                try await client.accountData.setDirectRoom(
                    roomId, for: selfId, isDirect: true)
            } catch {
                RelayLog.messaging.warning(
                    "m.direct record failed for \(roomId.value, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            }
        }
        return roomId.value
    }

    /// Add a room to a space.
    ///
    /// The child edge carries the local server as `via` so other users can
    /// route joins into the child.
    func addChildToSpace(childId: String, spaceId: String) async throws {
        guard let client else { return }
        try await client.spaces.addChild(
            RoomId(unchecked: childId),
            to: RoomId(unchecked: spaceId),
            via: localServerName.map { [$0] } ?? [])
    }

    /// Remove a room from a space.
    func removeChildFromSpace(childId: String, spaceId: String) async throws {
        guard let client else { return }
        try await client.spaces.removeChild(
            RoomId(unchecked: childId), from: RoomId(unchecked: spaceId))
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
        guard let client else { return ([], [], [], nil) }
        let (children, direct, edges, next) = try await client.spaces.hierarchy(
            RoomId(unchecked: spaceId),
            from: since.map(BatchToken.init(_:)),
            limit: 100)
        return (
            children,
            Set(direct.map(\.value)),
            edges,
            next?.value)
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
        guard let container = storeContainer else { return ([], [], nil) }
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
        guard let client else { return [] }
        return try await client.spaces.editableSpaces()
    }

    /// Joined children listed while leaving a space.
    func leaveCandidates(spaceId: String) async throws -> [LeaveSpaceChild] {
        guard let client else { return [] }
        return try await client.spaces.leaveCandidates(spaceId: RoomId(unchecked: spaceId))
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
                    avatarData = await self.shareCacheAvatarData(mxcURL: mxc, size: 72)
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
            scheduleRoomCacheRebuild()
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
    func bumpRevision(_ roomId: RoomId) {
        roomRevisions[roomId.value, default: 0] += 1
    }

    // MARK: - Private

    private func adopt(client: MatrixClient, userId: String) async {
        self.client = client
        authState = .loggedIn(userId: userId)
        remoteSignOutNoticed = false
        resetActivityState()
        let isOIDC = await client.session.isOIDC
        let hasRefreshToken = await client.session.refreshToken != nil
        RelayLog.session.debug(
            "Session adopted oidc=\(isOIDC, privacy: .public) hasRefreshToken=\(hasRefreshToken, privacy: .public)")
        startNetworkMonitor()
        // Publish device keys + one-time keys so peers can resolve this
        // device (verification requests otherwise go unanswered), then
        // route to-device crypto traffic and restore room keys. Bootstrap
        // failures are non-fatal: plaintext sync still works.
        do {
            try await RelayClient.bootstrapEncryption(
                on: client, keystore: keychain)
            await client.secrets.autoload()
            RelayLog.session.debug("Device keys published")
            recordActivity("Device keys published")
        } catch {
            RelayLog.session.warning(
                "Encryption bootstrap failed: \(error.localizedDescription, privacy: .private)")
            recordActivity("Encryption bootstrap failed")
        }
        await client.setRoomKeySharingPolicy(.crossSignedOnly)
        await client.configureEncryption()
        // Attach the normalized store before the first sync: every delta
        // persists through the writer, and the stored cursor turns the
        // first sync incremental on relaunch. Rooms render from disk
        // immediately (see `scheduleRoomCacheRebuild()`), before sync completes.
        await openStore(for: client)
        scheduleRoomCacheRebuild()
        RelayLog.store.debug("Store attached")
        syncState = .syncing
        do {
            RelayLog.sync.debug("Starting initial sync")
            try await initialSyncRoundTrip()
            RelayLog.sync.debug("Initial sync request done")
            await scheduleRoomCacheRebuild().value
            // Heal rooms whose avatar update sync missed (e.g. delivered
            // only inside a timeline window): one cheap state-event fetch
            // each. DMs are skipped since they present a member avatar.
            for room in rooms
                where room.avatarURL == nil && !room.presentsAsDirect
            {
                if await healMissingAvatar(roomId: room.roomId) {
                    RelayLog.store.info(
                        "Healed missing room avatar room=\(room.roomId.value, privacy: .private(mask: .hash))")
                }
            }
            await persistSessionLoudly(for: client, context: "initial sync")
            hasLoadedRooms = true
            syncState = .running
            RelayLog.sync.info("Initial sync completed")
            recordActivity("Initial sync completed")
            startVerificationMonitor()
            startSecretsMonitor()
            startNotificationMonitor()
            await refreshVerificationState()
            Task { @MainActor [weak self, client] in
                let count = await client.retryTimelineDecryption()
                guard let self, let currentClient = self.client,
                      currentClient === client, count > 0
                else { return }
                for room in self.rooms {
                    self.bumpRevision(room.roomId)
                }
                self.scheduleRoomCacheRebuild()
                RelayLog.store.info(
                    "Startup retry decrypted \(count, privacy: .public) stored events")
                self.recordActivity("Retried decryption for stored messages")
            }
        } catch is CancellationError {
            // The caller went away mid-sync (e.g. a torn-down view task),
            // not a sync failure: leave state alone, the live loop starting
            // below takes over.
            RelayLog.sync.debug("Initial sync cancelled by caller")
            recordActivity("Initial sync cancelled")
        } catch {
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
        refreshShareRoomCache()
        startSessionServices()
    }

    private func startSyncLoop() {
        guard let client, syncTask == nil else { return }
        syncStopRequested = false
        // The Labs sliding-sync experiment replaces the classic loop.
        // Unknown versions proceed optimistically; known-unsupported
        // servers fall back to classic sync (the toggle is disabled there).
        let useSliding = isSlidingSyncEnabled && client.canUseSlidingSync
        usingSlidingSync = useSliding
        syncTask = Task {
            do {
                if useSliding {
                    let subscriptions = Dictionary(uniqueKeysWithValues:
                        openRoomSubscriptions.map { roomId in
                            (roomId, SlidingSyncRoomSubscription(
                                requiredState: SlidingSyncClient.defaultLists["main"]?.requiredState,
                                timelineLimit: 50))
                        })
                    try await client.startSlidingSync(subscriptions: subscriptions)
                } else {
                    try await client.startSync(filter: .leanInitial)
                }
            } catch {
                if Self.isSessionInvalidation(error) {
                    // Verify on a fresh task: this task's epilogue clears
                    // `syncTask`, so resuming inline would orphan the
                    // replacement loop's handle.
                    let hint = Self.softLogoutHint(error)
                    Task {
                        await self.confirmSessionInvalidation(
                            source: "sync loop", softLogout: hint)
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
            syncTask = nil
        }
        startSyncWatchLoop()
    }

    /// Watchdog for silent sync-loop death. MatrixKit ends a revoked-token
    /// loop by finishing its delta stream (sync status back to `.idle`)
    /// rather than throwing, so `startSyncLoop` never sees it. When the
    /// loop dies unexpectedly with the network up, verify with `whoami`:
    /// a rejected token means remote sign-out, anything else restarts
    /// the loop and lets the SDK's own retry/backoff take over.
    private func startSyncWatchLoop() {
        guard syncWatchTask == nil else { return }
        syncWatchTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                await checkSyncLiveness()
            }
        }
    }

    private func checkSyncLiveness() async {
        guard !syncStopRequested, !remoteSignOutNoticed,
            isNetworkConnected, didFinishStartupSync,
            let client, case .loggedIn = authState,
            syncState == .running
        else { return }
        guard !isRestartingSync else { return }
        let status = usingSlidingSync ? client.slidingSyncStatus : client.syncStatus
        guard case .idle = status else {
            if syncStats.isStalled(restartedAt: lastSyncRestartAt) {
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
            syncStopRequested = false
            startSyncLoop()
        } catch {
            if Self.isSessionInvalidation(error) {
                handleRemoteSignOut(
                    softLogout: Self.softLogoutHint(error), source: "liveness probe")
            } else {
                RelayLog.sync.warning(
                    "Sync liveness probe failed, restarting loop: \(error.localizedDescription, privacy: .private)")
                syncStopRequested = false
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
        startVerificationMonitor()
        startSecretsMonitor()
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
            let startingFingerprint = await Self.fingerprint(of: starting.refreshToken)
            RelayLog.session.debug(
                "Reactive token refresh starting refreshToken=\(startingFingerprint, privacy: .public)")
            do {
                try await client.auth.refresh()
                if let self {
                    await self.persistRefreshedSession(for: client, generation: generation)
                }
            } catch {
                let rejected = await client.session.credentials
                let rejectedFingerprint = await Self.fingerprint(of: rejected.refreshToken)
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
        guard sessionPersistenceGeneration == generation else { return }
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
        guard wantSliding != usingSlidingSync else { return }
        syncStopRequested = true
        syncTask?.cancel()
        syncTask = nil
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
            "Scheduled token refresh starting refreshToken=\(Self.fingerprint(of: starting.refreshToken), privacy: .public)")
        do {
            try await client.auth.refresh()
            await persistSessionLoudly(for: client, context: "token refresh")
            RelayLog.session.debug("Session tokens refreshed")
        } catch {
            let rejected = await client.session.credentials
            RelayLog.session.warning(
                "Session token refresh failed refreshToken=\(Self.fingerprint(of: rejected.refreshToken), privacy: .public): \(error.localizedDescription, privacy: .private)")
            recordActivity("Session token refresh failed")
            if Self.isSessionInvalidation(error) {
                // The refresh token is dead; the access token may still
                // be alive, so probe before raising the sign-out alert.
                await verifySessionAfterSyncDeath()
            }
        }
    }

    private func startVerificationMonitor() {
        guard let client, verificationTask == nil else { return }
        verificationTask = Task {
            let stream = await client.verifications.events()
            for await event in stream {
                switch event {
                case .requestReceived(let request):
                    RelayLog.session.info(
                        "Verification request received from \(request.sender.value, privacy: .private(mask: .hash)) device \(request.deviceId, privacy: .private(mask: .hash))")
                    recordActivity("Verification request received")
                    pendingVerificationRequest = IncomingVerification(
                        flowId: request.transactionId,
                        deviceId: request.deviceId,
                        senderId: request.sender.value)
                case .sessionFinished:
                    recordActivity("Verification completed")
                    await refreshVerificationState()
                case .sasReady:
                    break
                case .failed(let transactionId, let message):
                    RelayLog.session.error(
                        "Verification failed \(transactionId, privacy: .private(mask: .hash)): \(message, privacy: .private)")
                    recordActivity("Verification failed")
                }
            }
        }
    }

    /// Watch for cross-signing secret completion (the peer approved key
    /// sharing after a secret-less self-verification) and heal the
    /// copied verification state so the banner clears live.
    private func startSecretsMonitor() {
        guard let client, secretsTask == nil else { return }
        secretsTask = Task {
            let stream = await client.secrets.events()
            for await _ in stream {
                RelayLog.session.info(
                    "Cross-signing secrets received: refreshing verification state")
                recordActivity("Cross-signing secrets received")
                await refreshVerificationState()
            }
        }
    }

    /// Subscribe to room-message notifications. Ends on cancellation.
    func notificationEvents() -> AsyncStream<RoomMessageNotification> {
        let (stream, continuation) = AsyncStream<RoomMessageNotification>.makeStream()
        notificationContinuations.append(continuation)
        return stream
    }

    private func notifyMessage(_ notification: RoomMessageNotification) {
        for continuation in notificationContinuations {
            continuation.yield(notification)
        }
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
        // The writer persisted this delta before fanning it out, so the
        // cache rebuild below observes it. Revision bumps wake timelines.
        for roomId in delta.joined.keys {
            syncJoinedRoomIds.insert(roomId.value)
            roomRevisions[roomId.value, default: 0] += 1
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
        for roomId in delta.invited.keys {
            roomRevisions[roomId.value, default: 0] += 1
        }
        for roomId in delta.left.keys {
            pendingJoinedRooms[roomId.value] = nil
            syncJoinedRoomIds.remove(roomId.value)
            roomRevisions[roomId.value, default: 0] += 1
        }
        scheduleRoomCacheRebuild()
        await updateTyping(from: delta)
        guard let client, let myId = client.userId else { return }
        logMembershipTransitions(delta)
        for (roomId, joined) in delta.joined where !joined.timeline.isEmpty {
            guard let room = storedRoom(roomId) else { continue }
            for event in joined.timeline {
                if let liveEventIds = delta.liveEventIds,
                    !liveEventIds[roomId, default: []].contains(event.eventId) {
                    continue
                }
                if event.type == "m.room.encrypted" { continue }
                guard event.type == EventType.roomMessage.rawValue,
                      !event.isRedacted,
                      event.sender != myId,
                      let content = event.messageContent,
                      !content.body.isEmpty,
                       content.relatesTo?.relType != .replacement,
                       (delta.liveEventIds != nil ||
                        event.originServerTs > lastNotifiedEventTimestamp[roomId.value, default: 0]),
                       !notifiedEventIds.contains(event.eventId.value)
                else { continue }
                let mode = await effectiveNotificationMode(for: room)
                guard mode != .mute else { continue }
                let mention = isMention(
                    body: content.body, mentions: content.mentions, myId: myId)
                if mode == .mentionsAndKeywordsOnly, !mention { continue }
                notifiedEventIds.insert(event.eventId.value)
                lastNotifiedEventTimestamp[roomId.value] = max(
                    lastNotifiedEventTimestamp[roomId.value, default: 0], event.originServerTs)
                notifyMessage(RoomMessageNotification(
                    eventId: event.eventId.value,
                    roomId: roomId.value,
                    roomName: room.displayName,
                    authorName: room.memberDetails[event.sender]?.displayname,
                    body: content.body,
                    isMention: mention,
                    isDirect: room.isDirect))
            }
        }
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
                self.scheduleRoomCacheRebuild()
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

    /// Whether a message body mentions the local user: an explicit
    /// `m.mentions` entry (user or `@room`), the body naming the user ID,
    /// or a highlight-keyword match.
    private func isMention(body: String, mentions: Mentions?, myId: UserId) -> Bool {
        if let mentions {
            if mentions.room == true { return true }
            if let userIds = mentions.userIds, userIds.contains(myId) { return true }
        }
        if body.localizedStandardContains(myId.value) { return true }
        for keyword in notificationKeywords where !keyword.isEmpty {
            if body.localizedStandardContains(keyword) { return true }
        }
        return false
    }

    /// Stop MatrixKit's own sync loops. Cancelling `syncTask` alone does
    /// not: it only awaits the call that spawns them.
    private func stopSDKSync() async {
        guard let client else { return }
        await client.stopSync()
        await client.stopSlidingSync()
    }

    private func stopTasks() {
        syncStopRequested = true
        syncTask?.cancel()
        syncTask = nil
        syncWatchTask?.cancel()
        syncWatchTask = nil
        roomRebuildTask?.cancel()
        roomRebuildTask = nil
        roomRebuildRequested = false
        verificationTask?.cancel()
        verificationTask = nil
        secretsTask?.cancel()
        secretsTask = nil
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
        monitor?.cancel()
        monitor = nil
        wakeTask?.cancel()
        wakeTask = nil
        syncRestartTask?.cancel()
        syncRestartTask = nil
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
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let connected = path.status == .satisfied
                let interfaces = path.availableInterfaces.map(\.name)
                let interfacesChanged = self.lastPathInterfaces.map { $0 != interfaces } ?? false
                self.lastPathInterfaces = interfaces
                self.isNetworkConnected = connected
                if !connected {
                    RelayLog.sync.warning("Connectivity lost")
                    self.recordActivity("Connectivity lost")
                    if self.syncState == .running || self.syncState == .syncing {
                        self.syncState = .offline
                    }
                    self.syncTask?.cancel()
                    self.syncTask = nil
                } else {
                    if self.syncState == .offline {
                        RelayLog.sync.info("Connectivity restored")
                        self.recordActivity("Connectivity restored")
                        self.syncState = .running
                        self.scheduleSyncRestart(reason: "connectivity restored")
                    } else if interfacesChanged {
                        RelayLog.sync.info("Network interfaces changed")
                        self.recordActivity("Network changed")
                        self.scheduleSyncRestart(reason: "network changed")
                    }
                    self.startSyncIfNeeded()
                }
            }
        }
        monitor.start(queue: .global(qos: .background))
    }

    private func startWakeObserver() {
        guard wakeTask == nil else { return }
        wakeTask = Task {
            let wakes = NSWorkspace.shared.notificationCenter.notifications(
                named: NSWorkspace.didWakeNotification)
            for await _ in wakes {
                RelayLog.sync.info("System woke")
                recordActivity("System woke")
                scheduleSyncRestart(reason: "system wake")
                // The keychain may have just become writable again
                // (it locks with the screen); land any pending
                // session persist.
                _ = await retryPendingSessionPersist()
            }
        }
    }

    /// Restart sync once network events have been quiet for a few
    /// seconds. Wake and interface changes arrive in bursts while the
    /// network is still coming up; restarting on the first event would
    /// dial connections that die when the path settles.
    private func scheduleSyncRestart(reason: String) {
        syncRestartTask?.cancel()
        syncRestartTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await restartSync(reason: reason)
        }
    }

    /// Flush pooled connections and restart the sync loop. Sleep and
    /// network changes leave dead sockets that the pool keeps handing
    /// out, stalling long-polls and sends alike. The SDK resumes from
    /// its stored cursor.
    private func restartSync(reason: String) async {
        guard let client, !isRestartingSync, !syncStopRequested, !remoteSignOutNoticed,
            isNetworkConnected, didFinishStartupSync
        else { return }
        isRestartingSync = true
        defer { isRestartingSync = false }
        RelayLog.sync.info("Restarting sync: \(reason, privacy: .public)")
        recordActivity("Sync restarted")
        syncTask?.cancel()
        syncTask = nil
        await stopSDKSync()
        await client.transport.resetConnections()
        lastSyncRestartAt = Date()
        startSyncLoop()
    }

    private func homeserverURL(_ homeserver: String) throws -> URL {
        let trimmed = homeserver.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixed = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: prefixed) else {
            throw RelayError.oauthInvalidURL
        }
        return url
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
            try await persistSession(for: client, generation: generation)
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
            generation: sessionPersistenceGeneration)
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

    /// Write the session to the keychain. Saves run one at a time and
    /// each reads its credentials only once the previous save has
    /// finished, so concurrent rotations can never leave an older
    /// token pair as the last write.
    private func persistSession(
        for client: MatrixClient, generation: UUID? = nil
    ) async throws {
        let previous = lastPersist
        let save = Task { @MainActor in
            _ = try? await previous?.value
            try await self.writeSession(for: client, generation: generation)
        }
        lastPersist = save
        try await save.value
    }

    private func writeSession(
        for client: MatrixClient, generation: UUID?
    ) async throws {
        guard
            let userId = client.userId?.value,
            let deviceId = client.deviceId?.value
        else {
            throw RelayError.notLoggedIn
        }
        let credentials = await client.session.credentials
        guard let accessToken = credentials.accessToken.nilIfEmpty else {
            throw RelayError.notLoggedIn
        }
        let stored = StoredSession(
            homeserver: client.homeserver.absoluteString,
            userId: userId,
            deviceId: deviceId,
            accessToken: accessToken,
            refreshToken: credentials.refreshToken,
            oidcClientId: credentials.oidcClientId,
            oidcTokenEndpoint: credentials.oidcTokenEndpoint,
            expiresAt: credentials.expiresAt)
        let data = try JSONEncoder().encode(stored)
        if let generation, generation != sessionPersistenceGeneration {
            throw CancellationError()
        }
        try await keychain.save(
            data,
            for: KeyStoreKey(
                service: Self.sessionService, account: Self.sessionAccount))
        RelayLog.session.debug(
            "Session persisted refreshToken=\(Self.fingerprint(of: credentials.refreshToken), privacy: .public)")
    }

    /// Short, non-reversible tag identifying a token in logs, so a
    /// rotation can be traced without exposing the secret.
    private static func fingerprint(of token: String?) -> String {
        guard let token else { return "none" }
        return SHA256.hash(data: Data(token.utf8)).prefix(4)
            .map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }

    // MARK: - Normalized store

    /// Open (creating) the per-user normalized store and wire it into
    /// the SDK: deltas persist through the writer, read markers heal
    /// through it, late-key decryption refreshes stored ciphertext, and
    /// space/search enrichment reads from it. The stored sync cursor
    /// makes the first sync incremental on relaunch.
    private func openStore(for client: MatrixClient) async {
        guard let userId = client.userId,
              let file = MatrixStore.databaseURL(for: userId),
              let container = try? MatrixStore.makeContainer(at: file)
        else {
            RelayLog.store.error("Normalized store unavailable; running without persistence")
            return
        }
        let writer = MatrixStoreWriter(modelContainer: container)
        do {
            try await writer.setLocalUser(userId)
        } catch {
            RelayLog.store.warning(
                "Store local-user setup failed: \(error.localizedDescription, privacy: .private)")
        }
        storeContainer = container
        storeWriter = writer
        let reader = MatrixStoreReader(modelContainer: container, localUser: userId)
        storeReader = reader
        timelinePayloadReader = TimelinePayloadReader(reader: reader)
        roomIndex =  RoomIndexBuilder(container: container, localUser: userId)
        messageSender =  MessageSender(
            messages: client.messages, media: client.media,
            rooms: client.rooms, roomState: client.roomState,
            accountData: client.accountData, roomCrypto: client.roomCrypto,
            writer: writer, reader: reader,
            localUser: userId, ownDeviceId: client.deviceId)
        await typingTracker.setLocalUser(userId)
        // Wired synchronously: the initial sync that follows must fold
        // through the writer, or its delta is never persisted.
        await client.addDeltaSink(writer)
        client.setMarkerHealer(writer)
        client.setCiphertextStore(writer)
        await client.setRoomStateProvider(
            NormalizedRoomStateProvider(modelContainer: container, writer: writer))
    }

    /// Schedule a background rebuild of the room snapshots. Called
    /// after the store attaches (instant launch from disk), after the
    /// initial sync, and after every live delta. Finished snapshots are
    /// assigned on the main actor, driving `@Observable` invalidation
    /// for every room-list reader. Bursts coalesce: at most one rebuild
    /// runs at a time, and requests landing mid-rebuild run once more.
    /// Returns the in-flight task so callers that need `rooms` to be
    /// current (e.g. before computing notification modes) can await it.
    @discardableResult
    private func scheduleRoomCacheRebuild() -> Task<Void, Never> {
        guard roomIndex != nil else {
            cachedRooms = []
            pendingJoinedRooms = [:]
            syncJoinedRoomIds = []
            cachedInvitedRooms = []
            return Task {}
        }
        if let roomRebuildTask {
            roomRebuildRequested = true
            return roomRebuildTask
        }
        let task = Task {
            repeat {
                roomRebuildRequested = false
                if let index = roomIndex {
                    let result = await index.rebuild()
                    let joinedRoomIds = Set(result.joined.map(\.id))
                    let syncedPendingIds = syncJoinedRoomIds.intersection(joinedRoomIds)
                    for roomId in syncedPendingIds {
                        pendingJoinedRooms[roomId] = nil
                    }
                    syncJoinedRoomIds.subtract(syncedPendingIds)
                    // Sorting value snapshots is main-thread-cheap; the
                    // store I/O and decoding already happened off-thread.
                    cachedRooms = result.joined.sorted {
                        Self.latestTimestamp(of: $0) > Self.latestTimestamp(of: $1)
                    }
                    cachedInvitedRooms = result.invited.sorted {
                        $0.displayName < $1.displayName
                    }
                    spaceChildIds = result.spaceChildren
                }
            } while roomRebuildRequested && !Task.isCancelled
            roomRebuildTask = nil
        }
        roomRebuildTask = task
        return task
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

    /// Map one store row to its room snapshot. Pure (over the row and
    /// its related rows) so the column mapping stays unit-tested.
    static nonisolated func relayRoom(
        row: SDRoom,
        members: [SDRoomMember],
        parentSpaceIds: Set<RoomId> = [],
        newestEventId: String? = nil,
        newestMessage: MessageEvent? = nil,
        localUser: UserId? = nil
    ) -> RelayRoom {
        var room = RelayRoom(
            roomId: RoomId(unchecked: row.roomId),
            displayName: row.roomId,
            membership: Membership(rawValue: row.membership) ?? .join,
            // Effective (client-estimated) unread, matching the old
            // live `unreadCount` semantics: the raw server count
            // alone undercounts (e.g. zeroed by a stale receipt).
            unreadCount: row.effectiveUnread,
            highlightCount: row.highlight,
            effectiveUnread: row.effectiveUnread,
            localUserId: localUser)
        room.name = row.name
        room.topic = row.topic
        room.avatarURL = row.avatarURL.flatMap { try? MXCURI($0) }
        room.canonicalAlias = row.canonicalAlias
        room.roomVersion = row.roomVersion
        room.firstUnreadEventId = row.firstUnreadEventId.map { EventId(unchecked: $0) }
        room.prevBatch = row.prevBatch.map { BatchToken($0) }
        room.fullyReadEventId = row.fullyRead.map { EventId(unchecked: $0) }
        room.isSpace = row.isSpace
        room.isFavourite = row.isFavourite
        room.isEncrypted = row.isEncrypted
        room.isDirect = row.isDirect
        room.successorRoomId = row.successorRoomId
        room.inviterId = row.inviterId.map { UserId(unchecked: $0) }
        room.parentSpaceIds = parentSpaceIds
        room.memberDetails = Dictionary(
            uniqueKeysWithValues: members.map {
                (UserId(unchecked: $0.userId), MemberContent(
                    membership: Membership(rawValue: $0.membership) ?? .join,
                    displayname: $0.displayname,
                    avatarUrl: $0.avatarUrl,
                    reason: $0.reason,
                    isDirect: $0.isDirect))
            })
        room.memberCount = members.count
        room.displayName = MatrixStoreReader.displayName(
            room: row, members: members, localUser: localUser?.value)
        // Pinned IDs and alt aliases are JSON blobs on the row.
        let decoder = JSONDecoder()
        if let data = row.pinnedEventIds,
           let ids = try? decoder.decode([String].self, from: data) {
            room.pinnedEventIds = ids
        }
        if let data = row.altAliases,
           let aliases = try? decoder.decode([String].self, from: data) {
            room.altAliases = aliases
        }
        room.newestEventId = newestEventId
        room.latestMessage = newestMessage
        return room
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
        guard let roomIndex else { return [:] }
        return await roomIndex.memberMap(roomId: roomId.value)
    }

    /// Member details and roles from the normalized store, built by the
    /// room-index actor rather than on the main actor.
    func roomMemberDetails(roomId: RoomId) async -> [RoomMemberDetails] {
        guard let roomIndex else { return [] }
        return await roomIndex.memberDetails(roomId: roomId.value)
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
        await scheduleRoomCacheRebuild().value
    }

    /// Live-window payload for a room, fetched independently of the
    /// room-list snapshot rebuild.
    func timelinePayload(roomId: RoomId, limit: Int) async -> TimelinePayload {
        guard let timelinePayloadReader else { return .empty }
        return await timelinePayloadReader.timelinePayload(roomId: roomId, limit: limit)
    }

    /// Store-backed payload centered on one anchor event. Returns nil when the
    /// anchor is not available in local SwiftData.
    func timelinePayloadAround(
        roomId: RoomId,
        anchorEventId: String,
        olderLimit: Int,
        newerLimit: Int
    ) async -> TimelinePayload? {
        guard let timelinePayloadReader else { return nil }
        return await timelinePayloadReader.timelinePayloadAround(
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
            await scheduleRoomCacheRebuild().value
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
            await scheduleRoomCacheRebuild().value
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
        guard let timelinePayloadReader else { return (nil, nil, nil) }
        return await timelinePayloadReader.markerSummary(roomId: roomId)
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
        scheduleRoomCacheRebuild()
        return true
    }

    /// Clear the store and cached rooms, staying logged in. The next
    /// sync rebuilds everything from scratch.
    private func resetStore() async {
        guard let userId = client?.userId,
              let file = MatrixStore.databaseURL(for: userId)
        else { return }
        MatrixStore.removeStoreFiles(file: file)
        roomRebuildTask?.cancel()
        roomRebuildTask = nil
        roomRebuildRequested = false
        roomIndex = nil
        timelinePayloadReader = nil
        messageSender = nil
        await typingTracker.setLocalUser(nil)
        storeContainer = nil
        storeWriter = nil
        storeReader = nil
        imagePackRefreshedRooms = []
        cachedRooms = []
        pendingJoinedRooms = [:]
        syncJoinedRoomIds = []
        cachedInvitedRooms = []
        roomRevisions = [:]
        typingRevisions = [:]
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

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
