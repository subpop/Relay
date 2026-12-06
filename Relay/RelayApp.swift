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

import AppIntents
import Intents
import MatrixKit
import MatrixRTC
import os
import RelayShared
import SwiftUI
import UserNotifications

/// The main entry point for the Relay macOS application.
///
/// ``RelayApp`` creates the ``RelayClient``, injects it into the SwiftUI environment,
/// manages the dock badge for unread counts, and posts local notifications for
/// incoming verification requests and room messages.
@main
struct RelayApp: App {
    /// `true` when Xcode is running the process solely to render SwiftUI
    /// previews. Checked once at launch so that heavy services (Matrix SDK,
    /// keychain, network monitor, etc.) are never created in preview mode.
    private static let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"

    @State private var client = RelayClient()
    @State private var callManager = CallManager()
    @State private var notificationDelegate = NotificationDelegate()
    @State private var appActions = AppActions()
    @State private var composeDraftStore = ComposeDraftStore()
    @State private var showClearCacheConfirmation = false
    @State private var shieldResizeGuard = ShieldResizeGuard()

    /// GIF search backend (GIPHY). Empty API keys fail gracefully in the picker.
    private var gifSearchService: any GIFSearchServiceProtocol {
        GiphyService(apiKey: Secrets.giphyAPIKey ?? "", identityStore: .shared)
    }

    @Environment(\.openWindow) private var openWindow

    @AppStorage("appearance.mode") private var appearanceMode: AppAppearance = .system

    var body: some Scene {
        WindowGroup(id: "main") {
            contentView
        }
        .defaultSize(width: 880, height: 560)
        .commands {
            FileMenuCommands(appActions: appActions)
            CallMenuCommands(appActions: appActions, callManager: callManager)
            EditLastMessageCommand(appActions: appActions)
            SearchCommand(appActions: appActions)
            QuickSwitchCommand(appActions: appActions)
            MarkAllRoomsAsReadCommand(client: client)
            SettingsCommands()
            SidebarCommands()
            SpaceRailCommands()
            InspectorCommands()
            TextSizeCommands()
            CallVideoCommands(callManager: callManager)
            CommandGroup(before: .appTermination) {
                Button("Clear Cache…") {
                    showClearCacheConfirmation = true
                }
            }
            CommandGroup(after: .windowArrangement) {
                Button("Relay") {
                    NSApp.activate()
                    if let window = NSApplication.shared.windows.first(where: { $0.canBecomeMain }) {
                        window.deminiaturize(nil)
                        window.makeKeyAndOrderFront(nil)
                    } else {
                        openWindow(id: "main")
                    }
                }
                .keyboardShortcut("0", modifiers: .command)
            }
        }

        Window("Settings", id: SettingsWindowID.value) {
            SettingsView()
                .environment(client)
                .environment(\.errorReporter, client.errorReporter)
                .environment(\.gifSearchService, gifSearchService)
                .preferredColorScheme(appearanceMode.colorScheme)
        }
        .defaultSize(width: 820, height: 560)
        .windowResizability(.contentMinSize)
        .commandsRemoved()

        Window("Activity", id: "activity") {
            ActivityView()
                .environment(client)
                .preferredColorScheme(appearanceMode.colorScheme)
        }
        .defaultSize(width: 480, height: 600)
        .keyboardShortcut("a", modifiers: [.option, .command])

        Window("Call", id: "call") {
            CallWindowView()
                .environment(\.callManager, callManager)
                // Calls are always dark, like FaceTime, including the
                // title bar macOS shows in full screen.
                .preferredColorScheme(.dark)
        }
        // Only a started call opens this window; a Window menu item would
        // open it empty.
        .commandsRemoved()
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        // A principal window, so a call can go full screen; auxiliary
        // windows only zoom.
        .windowManagerRole(.principal)
        .defaultSize(width: 440, height: 600)
        .defaultPosition(.topTrailing)
        .defaultLaunchBehavior(.suppressed)
    }

    /// The root content view, configured with real services at runtime or
    /// a bare client during Xcode previews.
    @ViewBuilder private var contentView: some View {
        if Self.isPreview {
            ContentView()
                .environment(client)
                .environment(appActions)
                .preferredColorScheme(appearanceMode.colorScheme)
        } else {
            ContentView()
                .environment(client)
                .environment(\.errorReporter, client.errorReporter)
                .environment(\.callManager, callManager)
                .environment(\.composeDraftStore, composeDraftStore)
                .environment(\.gifSearchService, gifSearchService)
                .environment(\.emoticonImageLoader, EmoticonImageLoader { [client] uri in
                    await client.emoticonImage(mxcURI: uri)
                })
                .environment(appActions)
                .onChange(of: client.pendingVerificationRequest?.id) { _, newValue in
                    if newValue != nil, let request = client.pendingVerificationRequest {
                        postVerificationNotification(request: request)
                    }
                }
                .onOpenURL { url in
                    if let uri = MatrixURI(url: url) {
                        RelayLog.app.info("Received deep link url=\(url.absoluteString, privacy: .private)")
                        client.pendingDeepLink = uri
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    checkForPendingShare()
                }
                .onContinueUserActivity(NSStringFromClass(INSendMessageIntent.self)) { activity in
                    if let intent = activity.interaction?.intent as? INSendMessageIntent,
                       let roomId = intent.conversationIdentifier {
                        RelayLog.sharing.info("Received share suggestion room=\(roomId, privacy: .private(mask: .hash))")
                        UserDefaults.standard.set(roomId, forKey: "selectedRoomId")
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { notification in
                    guard let window = notification.object as? NSWindow, window.canBecomeMain else { return }
                    shieldResizeGuard.windowDidResize(window)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { notification in
                    guard let window = notification.object as? NSWindow, window.canBecomeMain else { return }
                    shieldResizeGuard.windowDidChangeOcclusionState(window)
                }
                .task {
                    await setupNotifications()
                }
                .task {
                    // Lets RelayFocusFilter reach the client when a Focus changes.
                    let client = client
                    AppDependencyManager.shared.add(dependency: client)
                    // A Focus may already be on: the system only runs the
                    // filter when one changes.
                    if let filter = try? await RelayFocusFilter.current {
                        await client.applyFocusFilter(
                            silencesCalls: filter.silencesCalls,
                            showsUnavailable: filter.showsUnavailable,
                            statusMessage: filter.statusMessage)
                    }
                }
                .task {
                    await DockBadgeController(client: client).run()
                }
                .task {
                    await RingingWindowController(
                        client: client, callManager: callManager, appActions: appActions
                    ).run()
                }
                .task {
                    for await event in client.notificationEvents() {
                        handleNotificationEvent(event)
                    }
                }
                .alert("Clear Cache", isPresented: $showClearCacheConfirmation) {
                    Button("Cancel", role: .cancel) {}
                    Button("Clear Cache", role: .destructive) {
                        Task { await client.clearLocalData() }
                    }
                } message: {
                    Text("This will delete all locally cached data and resync from the server. You will remain logged in.")
                }
                .preferredColorScheme(appearanceMode.colorScheme)
        }
    }

    // MARK: - Notifications

    private func setupNotifications() async {
        let center = UNUserNotificationCenter.current()
        center.delegate = notificationDelegate
        notificationDelegate.client = client
        notificationDelegate.appActions = appActions
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            RelayLog.calls.info("Notification authorization granted=\(granted, privacy: .public)")
        } catch {
            // Without it, notifications (including calls ringing while Relay
            // is in the background) aren't shown.
            RelayLog.calls.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)")
        }

        // Register the verification request notification category with an Accept action.
        let acceptAction = UNNotificationAction(
            identifier: NotificationDelegate.acceptActionIdentifier,
            title: "Accept",
            options: [.foreground]
        )
        let verificationCategory = UNNotificationCategory(
            identifier: NotificationDelegate.verificationCategoryIdentifier,
            actions: [acceptAction],
            intentIdentifiers: []
        )
        let roomMessageCategory = UNNotificationCategory(
            identifier: NotificationDelegate.roomMessageCategoryIdentifier,
            actions: [],
            intentIdentifiers: []
        )
        center.setNotificationCategories([
            verificationCategory, roomMessageCategory, CallRingNotification.category,
        ])
    }

    /// Checks the app group container for a pending share from the share extension.
    ///
    /// The extension writes the share ID to the ``PendingShareStore`` signal
    /// file and activates the app. This method reads that file, loads the corresponding pending share
    /// record, navigates to the target room, stages the attachments in the
    /// compose bar for user review, and prefills any shared text (e.g. a URL
    /// from Safari) into the compose draft.
    private func checkForPendingShare() {
        guard let container = AppGroup.containerURL else { return }

        let signalURL = container.appending(path: PendingShareStore.signalFilename)
        guard let idString = try? String(contentsOf: signalURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let shareId = UUID(uuidString: idString) else {
            return
        }

        // Remove the signal file immediately to avoid re-processing.
        try? FileManager.default.removeItem(at: signalURL)

        let pendingShares = PendingShareStore.loadAll()
        guard let share = pendingShares.first(where: { $0.id == shareId }) else {
            RelayLog.sharing.warning("Pending share not found id=\(idString, privacy: .private(mask: .hash))")
            return
        }

        RelayLog.sharing.info("Share handoff files=\(share.filenames.count, privacy: .public) room=\(share.roomId, privacy: .private(mask: .hash))")

        // Navigate to the target room.
        UserDefaults.standard.set(share.roomId, forKey: "selectedRoomId")

        // Resolve file URLs from the app group container and stage them.
        let fileURLs = share.filenames.compactMap { PendingShareStore.fileURL(for: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }

        let sharedText: String? = {
            guard let text = share.text,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return text
        }()

        guard !fileURLs.isEmpty || sharedText != nil else {
            RelayLog.sharing.warning("No valid content found for pending share id=\(idString, privacy: .private(mask: .hash))")
            PendingShareStore.remove(id: shareId)
            return
        }

        // Stage attachments and prefill shared text in the compose bar for
        // the target room.
        let draft = composeDraftStore.draft(for: share.roomId)
        if !fileURLs.isEmpty {
            draft.stageAttachments(fileURLs, errorReporter: ErrorReporter())
        }
        if let sharedText {
            if draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                draft.text = sharedText
            } else {
                draft.text += "\n" + sharedText
            }
        }

        // Remove the pending share record (files will be cleaned up after send
        // by TimelineViewModel.sendAttachment, which deletes the temp URL).
        PendingShareStore.remove(id: shareId)
    }

    private func postVerificationNotification(request: RelayClient.IncomingVerification) {
        let content = UNMutableNotificationContent()
        content.title = "Verification Request"
        content.body = "Another device (\(request.deviceId)) wants to verify this session."
        content.sound = .default
        content.categoryIdentifier = NotificationDelegate.verificationCategoryIdentifier
        content.userInfo = ["flowId": request.flowId]

        let notificationRequest = UNNotificationRequest(
            identifier: "verification-\(request.flowId)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(notificationRequest)
    }

    /// Post a local banner for an incoming room message.
    ///
    /// Direct chats show the room name; group rooms show "author in room".
    /// When the app is active with the room open, the banner is suppressed
    /// (`.passive`) but the sound still plays.
    private func handleNotificationEvent(_ event: RelayClient.RoomMessageNotification) {
        let content = UNMutableNotificationContent()
        content.title = event.isDirect ? event.roomName : "\(event.authorName ?? "Unknown sender") in \(event.roomName)"
        content.body = event.body
        content.sound = .default
        content.threadIdentifier = event.roomId
        content.userInfo = ["roomId": event.roomId]
        content.categoryIdentifier = NotificationDelegate.roomMessageCategoryIdentifier
        if NSApp.isActive && UserDefaults.standard.string(forKey: "selectedRoomId") == event.roomId {
            content.interruptionLevel = .passive
        }

        let notificationRequest = UNNotificationRequest(
            identifier: "message-\(event.eventId)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(notificationRequest)
    }
}

private enum SettingsWindowID {
    static let value = "settings"
}

struct SettingsCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                openWindow(id: SettingsWindowID.value)
            }
            .keyboardShortcut(",", modifiers: .command)
        }
    }
}

// MARK: - App Actions

/// Shared observable state that bridges menu commands with the main view hierarchy.
///
/// ``AppActions`` is created at the app level and injected into both the SwiftUI
/// environment (for views) and the ``FileMenuCommands`` struct. ``MainView``
/// observes these flags and presents the corresponding UI.
@Observable
final class AppActions {
    var showCreateRoom = false
    var showCreateSpace = false
    var showCreateDirectMessage = false
    var showJoinRoom = false
    var showInviteUser = false
    var inviteTargetRoomId: String?
    var showBrowseRooms = false
    var focusSearch = false
    var showQuickSwitch = false
    /// The currently focused timeline's edit-last-message action, if any.
    ///
    /// Plain registry slot replacing the old focused-value publishing: the
    /// focused ``TimelineView`` installs a stable closure here and withdraws
    /// it on disappear, so the command graph never republishes per render
    /// (which tore down the open Window menu on Tahoe).
    var editLastMessageTarget: EditLastMessageTarget?
    /// The selected room's call command titles, published by ``MainView``;
    /// nil when there's no room to call from or a call is already active.
    var callCommandTitles: CallCommandTitles?
    /// Set by a call command; ``MainView`` handles it and clears it.
    var requestedCallIntent: CallApplication.Intent?
    /// An incoming call the user accepted from the ringing window;
    /// ``MainView`` opens its room, joins, and clears it.
    var acceptedRing: AcceptedRing?
}

/// An incoming call to join, and with which media.
struct AcceptedRing: Equatable {
    var roomId: RoomId
    var intent: CallApplication.Intent
}

/// The File menu's call command titles, matching the Call button's choices
/// (e.g. "Start Video Call" or "Join with Video").
struct CallCommandTitles: Equatable {
    var video: String
    var audio: String
}

/// The focused timeline's edit-last-message action, published through
/// ``AppActions`` instead of the focus system.
struct EditLastMessageTarget {
    /// Identifies the registering timeline; used so a disappearing timeline
    /// only withdraws its own registration.
    let owner: AnyObject
    let perform: () -> Void
}

// MARK: - File Menu Commands

/// Replaces the default File menu items with room-related commands.
///
/// The standard "New Window" item is removed since Relay supports only a single window.
struct FileMenuCommands: Commands {
    let appActions: AppActions

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Create Room…") {
                appActions.showCreateRoom = true
            }
            .keyboardShortcut("n", modifiers: .command)

            Button("Create Space…") {
                appActions.showCreateSpace = true
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Button("Create Direct Message…") {
                appActions.showCreateDirectMessage = true
            }
            .keyboardShortcut("n", modifiers: [.command, .control])

            Divider()

            Button("Join Room…") {
                appActions.showJoinRoom = true
            }
            .keyboardShortcut("j", modifiers: .command)

            Button("Invite User…") {
                appActions.showInviteUser = true
            }
            .disabled(appActions.inviteTargetRoomId == nil)

            Button("Browse Rooms…") {
                appActions.showBrowseRooms = true
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
        }
    }
}

// MARK: - Call Commands

/// Adds the selected room's call commands to the File menu, so the
/// toolbar's Call button is also reachable from the menu bar. They take the
/// same path as the button: when calls can't be made in the room, they show
/// its explanation.
struct CallMenuCommands: Commands {
    let appActions: AppActions
    let callManager: CallManager

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Divider()
            Button(titles.video) {
                appActions.requestedCallIntent = .video
            }
            .disabled(appActions.callCommandTitles == nil)
            Button(titles.audio) {
                appActions.requestedCallIntent = .audio
            }
            .disabled(appActions.callCommandTitles == nil)
            Button(isSharingScreen
                ? String(localized: "Stop Sharing Screen", comment: "File menu: stop sharing the screen in a call")
                : String(localized: "Share Screen…", comment: "File menu: share a screen, window or app in a call")
            ) {
                let call = callManager.activeCallViewModel
                Task { try? await call?.toggleScreenShare() }
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(callManager.activeCallViewModel?.state != .connected)
        }
    }

    private var isSharingScreen: Bool {
        callManager.activeCallViewModel?.isLocalScreenShareEnabled == true
    }

    /// The published titles, or the "Start" titles while disabled.
    private var titles: CallCommandTitles {
        appActions.callCommandTitles ?? {
            let choice = CallJoinChoice(memberIntents: [])
            return CallCommandTitles(video: choice.title(for: .video), audio: choice.title(for: .audio))
        }()
    }
}

// MARK: - Edit Last Message Command

/// Adds an "Edit Last Message" item (⌘E) to the Edit menu.
///
/// The command resolves its target through ``AppActions/editLastMessageTarget``,
/// published by the focused ``TimelineView``. When a timeline is focused and
/// contains at least one outgoing text message, pressing ⌘E starts editing
/// that message. Deliberately focus-free: publishing through the focus system
/// re-resolved the command graph on every render, which tore down the open
/// Window menu on Tahoe.
struct EditLastMessageCommand: Commands {
    let appActions: AppActions

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Button("Edit Last Message") {
                appActions.editLastMessageTarget?.perform()
            }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(appActions.editLastMessageTarget == nil)
        }
    }
}

// MARK: - Search Command

/// Adds a "Search…" item (⌘G) to the Edit menu.
///
/// When pressed, the command sets ``AppActions/focusSearch`` to `true`.
/// ``MainView`` observes this flag and moves keyboard focus to the
/// toolbar search field.
struct SearchCommand: Commands {
    let appActions: AppActions

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Search\u{2026}") {
                appActions.focusSearch = true
            }
            .keyboardShortcut("g", modifiers: .command)
        }
    }
}

// MARK: - Quick Switch Command

/// Adds a "Quick Switch…" item (⌘K) to the Edit menu.
///
/// When pressed, the command sets ``AppActions/showQuickSwitch`` to `true`.
/// ``MainView`` observes this flag and presents the quick room switch overlay.
struct QuickSwitchCommand: Commands {
    let appActions: AppActions

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Quick Switch\u{2026}") {
                appActions.showQuickSwitch = true
            }
            .keyboardShortcut("k", modifiers: .command)
        }
    }
}

// MARK: - Mark All as Read Command

/// Adds a "Mark All as Read" item (Shift-Esc) to the Edit menu.
///
/// Marks every joined room read, including muted ones. Menu-item-only:
/// no toolbar or sidebar surface. Disabled when logged out or when no
/// joined room shows an unread count.
struct MarkAllRoomsAsReadCommand: Commands {
    let client: RelayClient

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Mark All as Read") {
                Task { await client.markAllRoomsAsRead() }
            }
            .keyboardShortcut(.escape, modifiers: .shift)
            .disabled(!canMarkAllRead)
        }
    }

    private var canMarkAllRead: Bool {
        guard case .loggedIn = client.authState else { return false }
        return client.rooms.contains { client.displayUnreadCount(for: $0) > 0 }
    }
}

// MARK: - Space Rail Commands

/// Adds a rail visibility command beside the sidebar command in the View menu.
struct SpaceRailCommands: Commands {
    @AppStorage("showSpaceRail") private var showSpaceRail = true

    var body: some Commands {
        CommandGroup(before: .sidebar) {
            if showSpaceRail {
                Button("Hide Spaces") { showSpaceRail = false }
            } else {
                Button("Show Spaces") { showSpaceRail = true }
            }
        }
    }
}

// MARK: - Text Size Commands

/// Adds message text-zoom items to the View menu: Increase Text Size (⌘+),
/// Reset Text Size (⌥⌘0), and Decrease Text Size (⌘−).
///
/// Each adjusts ``MessageTextScale``, which rescales the conversation text,
/// mention pills, and the compose field together.
struct TextSizeCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Divider()
            Button("Increase Text Size") {
                MessageTextScale.increase()
            }
            .keyboardShortcut("+", modifiers: .command)

            Button("Reset Text Size") {
                MessageTextScale.reset()
            }
            .keyboardShortcut("0", modifiers: [.option, .command])

            Button("Decrease Text Size") {
                MessageTextScale.decrease()
            }
            .keyboardShortcut("-", modifiers: .command)
        }
    }
}

// MARK: - Call Video Commands

/// Adds Fill Call Window to the View menu: whether a one-to-one call's
/// video fills the call window, cropping its edges, or fits whole. The
/// choice is remembered; pinching the video changes it too.
struct CallVideoCommands: Commands {
    let callManager: CallManager
    @AppStorage(CallView.fillsVideoKey) private var fillsVideo = false

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Divider()
            Toggle(String(localized: "Fill Call Window", comment: "View menu: crop the call video to fill the call window"),
                   isOn: $fillsVideo)
                .disabled(!callManager.hasActiveCall)
        }
    }
}

// MARK: - Notification Delegate

/// Handles notification presentation and user interactions for local notifications.
///
/// When the user taps the verification notification or its "Accept" action,
/// the delegate accepts the pending request (Accept) or opens the
/// verification sheet with the Accept/Decline prompt (tap).
/// When the user taps a room message notification, the delegate navigates to
/// that room by setting the `selectedRoomId` in `UserDefaults`.
@Observable
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let verificationCategoryIdentifier = "VERIFICATION_REQUEST"
    nonisolated static let acceptActionIdentifier = "ACCEPT_VERIFICATION"
    nonisolated static let roomMessageCategoryIdentifier = "ROOM_MESSAGE"

    weak var client: RelayClient?
    weak var appActions: AppActions?

    /// Show notifications even when the app is in the foreground.
    ///
    /// When a notification has `.passive` interruption level (set when the user is
    /// actively viewing the room), the banner is suppressed but the sound still plays.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        if notification.request.content.interruptionLevel == .passive {
            return [.sound]
        }
        return [.banner, .sound]
    }

    /// Handle the user tapping a notification.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content

        if content.categoryIdentifier == Self.verificationCategoryIdentifier {
            if response.actionIdentifier == Self.acceptActionIdentifier {
                await client?.acceptPendingVerificationRequest()
            } else {
                await MainActor.run {
                    client?.shouldPresentVerificationSheet = true
                }
            }
            return
        }

        if content.categoryIdentifier == CallRingNotification.categoryIdentifier {
            await handleCallResponse(
                response.actionIdentifier,
                roomId: content.userInfo[CallRingNotification.roomIdKey] as? String,
                inviteId: content.userInfo[CallRingNotification.inviteIdKey] as? String)
            return
        }

        if content.categoryIdentifier == Self.roomMessageCategoryIdentifier {
            let roomId = content.userInfo["roomId"] as? String
            await MainActor.run {
                if let roomId {
                    UserDefaults.standard.set(roomId, forKey: "selectedRoomId")
                }
                NSApp.activate()
                if let window = NSApplication.shared.windows.first(where: { $0.canBecomeMain }) {
                    window.deminiaturize(nil)
                    window.makeKeyAndOrderFront(nil)
                }
            }
            return
        }
    }

    /// Accept or decline an incoming call from its notification. Clicking
    /// the notification itself just brings Relay forward, where the ring
    /// moves into the ringing window.
    @MainActor
    private func handleCallResponse(_ action: String, roomId: String?, inviteId: String?) async {
        guard
            let client, let roomId, let inviteId,
            let ring = client.activeRings[RoomId(unchecked: roomId)],
            ring.id == EventId(unchecked: inviteId)
        else { return }
        switch action {
        case CallRingNotification.acceptVideoActionIdentifier,
             CallRingNotification.acceptAudioActionIdentifier:
            client.dismissRing(ring)
            appActions?.acceptedRing = AcceptedRing(
                roomId: ring.roomId,
                intent: action == CallRingNotification.acceptVideoActionIdentifier ? .video : .audio)
            NSApp.activate()
        case CallRingNotification.declineActionIdentifier:
            await client.declineRing(ring)
        default:
            NSApp.activate()
        }
    }
}
