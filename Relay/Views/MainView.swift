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
import OSLog
import SwiftUI

private nonisolated let mainViewSignposter = OSSignposter(
    subsystem: "app.subpop.Relay.performance", category: "RoomSwitch")
private nonisolated let mainViewRowsSignposter = OSSignposter(
    subsystem: "app.subpop.Relay.performance", category: "RoomList")
/// The primary navigation view shown after login, with a room list sidebar and detail area.
struct MainView: View {
    @Environment(RelayClient.self) private var client
    @Environment(\.errorReporter) private var errorReporter
    @Environment(\.callManager) private var callManager
    @Environment(\.openWindow) private var openWindow
    @Environment(AppActions.self) private var appActions
    @AppStorage("selectedRoomId") private var selectedRoomId: String?
    @AppStorage("showSpaceRail") private var showSpaceRail = true
    @State private var selectedSpaceId: String?
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var showQuickSwitch = false
    @State private var timelineViewModel: TimelineViewModel?
    @State private var focusedMessageId: String?
    @State private var joinRoomIdentifier: String?
    @State private var showInspector = false
    /// Call availability for the selected room; nil while checking.
    @State private var callAvailability: RTCCallAvailability?
    /// The room `callAvailability` was checked for. Rechecks of the same
    /// room keep the previous answer until the new one arrives, so room
    /// updates don't flash the Call button through its checking state.
    @State private var callAvailabilityRoomId: String?
    /// Who is already in the selected room's call, for the Call button's
    /// media choice.
    @State private var callJoinChoice = CallJoinChoice(memberIntents: [])
    @AppStorage(CallJoinChoice.preferredIntentKey) private var preferredCallIntent = CallApplication.Intent.video
    /// The media to join with once the user confirms enabling calls.
    @State private var pendingCallIntent: CallApplication.Intent?
    /// Whether the Call button's explanation of why calls are unavailable
    /// is showing.
    @State private var isShowingCallExplanation = false
    @State private var inspectorProfile: UserProfile?
    @State private var inspectorTab: InspectorTab?
    @State private var inspectorSelectedTab: InspectorTab = .general
    @State private var searchModel = SearchViewModel()
    @FocusState private var isSearchFocused: Bool
    @State private var verificationModel: SessionVerificationViewModel?
    @Namespace private var toolbarNamespace

    var body: some View {
        navigationContent
        .overlay {
            if showQuickSwitch {
                quickSwitchOverlay
            }
        }
        .onChange(of: appActions.showQuickSwitch) { _, shouldShow in
            if shouldShow {
                appActions.showQuickSwitch = false
                showQuickSwitch = true
            }
        }
        .onChange(of: callCommandTitles, initial: true) { _, titles in
            appActions.callCommandTitles = titles
        }
        .onChange(of: appActions.requestedCallIntent) { _, intent in
            guard let intent else { return }
            appActions.requestedCallIntent = nil
            guard let room = currentRoom, room.membership == .join else { return }
            requestCall(
                in: room, intent: intent,
                action: CallButtonState(callAvailability, serverName: homeserverName).action)
        }
        .onChange(of: appActions.acceptedRing) { _, accepted in
            guard let accepted else { return }
            appActions.acceptedRing = nil
            selectedRoomId = accepted.roomId.value
            guard let room = client.storedRoom(accepted.roomId) else { return }
            startCall(in: room, intent: accepted.intent)
        }
        .onDisappear {
            appActions.callCommandTitles = nil
        }
        .onChange(of: client.shouldPresentVerificationSheet) { _, shouldPresent in
            guard shouldPresent else { return }
            client.shouldPresentVerificationSheet = false
            presentVerificationSheet()
        }
        .sheet(item: $verificationModel) { model in
            VerificationSheet(viewModel: model)
        }
    }

    /// Presents the session verification sheet. An accepted incoming
    /// session continues its handshake; a pending request opens the
    /// Accept/Decline prompt without sending anything. The sheet never
    /// opens on its own — entry is always an explicit user action
    /// (banner, notification, or Verify button).
    private func presentVerificationSheet() {
        if let session = client.activeVerificationSession {
            client.activeVerificationSession = nil
            verificationModel = SessionVerificationViewModel(client: client, session: session)
        } else if let request = client.pendingVerificationRequest {
            verificationModel = SessionVerificationViewModel(client: client, incoming: request)
        } else {
            verificationModel = client.makeSessionVerificationViewModel()
        }
    }

    private var quickSwitchOverlay: some View {
        ZStack {
            Color.black.opacity(0.3)
                .ignoresSafeArea()
                .onTapGesture { showQuickSwitch = false }

            VStack {
                QuickRoomSwitchView(
                    rooms: roomRows,
                    selectedRoomId: $selectedRoomId,
                    isPresented: $showQuickSwitch
                )
                .padding(.top, 80)
                Spacer()
            }
        }
    }

    private var navigationContent: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            HStack(spacing: 0) {
                if showsSpaceRail {
                    spaceRailView
                }
                sidebarColumn
            }
            .frame(minWidth: 100 + railWidth)
            .navigationSplitViewColumnWidth(
                min: 100 + railWidth,
                ideal: 250 + railWidth,
                max: 310 + railWidth)
            .toolbar(removing: .sidebarToggle)
            .toolbar {
                if columnVisibility != .detailOnly {
                    ToolbarItem(placement: .automatic) {
                        Button("Toggle Sidebar", systemImage: "sidebar.left") {
                            withAnimation {
                                columnVisibility = .detailOnly
                            }
                        }
                    }
                    ToolbarSpacer(placement: .automatic)
                }
            }
        } detail: {
            detailContent
                .navigationSplitViewColumnWidth(min: 440, ideal: 540)
                .frame(minHeight: 340)
                .toolbar { windowToolbarContent }
                .task(id: callAvailabilityKey) {
                    guard let room = currentRoom, room.membership == .join else {
                        callAvailability = nil
                        callAvailabilityRoomId = nil
                        return
                    }
                    let roomId = room.roomId.value
                    if callAvailabilityRoomId != roomId {
                        callAvailability = nil
                        callAvailabilityRoomId = roomId
                    }
                    let availability = await client.callAvailability(roomId: roomId)
                    callAvailability = availability
                    // Who is in the call doesn't matter when calls can't
                    // be made; skip reading the slot again.
                    callJoinChoice = availability == .serverUnsupported
                        ? CallJoinChoice(memberIntents: [])
                        : await client.callJoinChoice(roomId: roomId)
                }
        }
        .navigationTitle("")
        .inspector(isPresented: inspectorPresented) {
            inspectorContent
                .inspectorColumnWidth(260)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: searchModel.searchText) { _, _ in
            searchModel.errorReporter = errorReporter
            searchModel.updateSearch(client: client, roomId: selectedRoomId)
        }
        .onChange(of: searchModel.isActive) { _, active in
            guard !active else { return }
            searchModel.scope = .room
            searchModel.updateSearch(client: client, roomId: selectedRoomId)
        }
        .onChange(of: selectedRoomId) { _, roomId in
            updateInviteTarget()
            mainViewSignposter.emitEvent("roomSelectionChanged")
            guard searchModel.isActive else { return }
            searchModel.errorReporter = errorReporter
            searchModel.selectedRoomChanged(client: client, roomId: roomId)
        }
        .onChange(of: appActions.focusSearch) { _, shouldFocus in
            if shouldFocus {
                appActions.focusSearch = false
                columnVisibility = .all
                isSearchFocused = true
            }
        }
        .sheet(isPresented: Binding(
            get: { appActions.showCreateRoom },
            set: { appActions.showCreateRoom = $0 }
        )) {
            CreateEntitySheet(kind: .room, selectedRoomId: $selectedRoomId)
        }
        .sheet(isPresented: Binding(
            get: { appActions.showCreateSpace },
            set: { appActions.showCreateSpace = $0 }
        )) {
            CreateEntitySheet(kind: .space, selectedRoomId: $selectedRoomId)
        }
        .sheet(isPresented: Binding(
            get: { appActions.showJoinRoom },
            set: {
                appActions.showJoinRoom = $0
                if !$0 {
                    joinRoomIdentifier = nil
                }
            }
        )) {
            JoinRoomSheet(
                selectedRoomId: $selectedRoomId,
                initialIdentifier: joinRoomIdentifier ?? "")
        }
        .sheet(isPresented: Binding(
            get: { appActions.showInviteUser },
            set: { appActions.showInviteUser = $0 }
        )) {
            if let roomId = appActions.inviteTargetRoomId {
                InviteUserSheet(
                    roomId: roomId,
                    destinationName: inviteDestinationName(for: roomId)
                )
            }
        }
        .sheet(isPresented: Binding(
            get: { appActions.showBrowseRooms },
            set: { appActions.showBrowseRooms = $0 }
        )) {
            BrowseRoomsView(selectedRoomId: $selectedRoomId)
        }
        .sheet(isPresented: Binding(
            get: { appActions.showCreateDirectMessage },
            set: { appActions.showCreateDirectMessage = $0 }
        )) {
            NewDirectMessageSheet(selectedRoomId: $selectedRoomId)
        }
        .onChange(of: selectedSpaceId) {
            if selectedSpaceId != nil {
                selectedRoomId = nil
            }
            updateInviteTarget()
        }
        .onChange(of: client.rooms.map(\.roomId.value)) {
            updateInviteTarget()
        }
        .onChange(of: client.spaces.map(\.roomId.value)) {
            if let selectedSpaceId,
                !client.spaces.contains(where: { $0.roomId.value == selectedSpaceId })
            {
                self.selectedSpaceId = nil
            }
            updateInviteTarget()
        }
        .onChange(of: client.pendingDeepLink) { _, deepLink in
            guard let deepLink else { return }
            handleDeepLink(deepLink)
        }
        .onAppear {
            updateInviteTarget()
            if let deepLink = client.pendingDeepLink {
                handleDeepLink(deepLink)
            }
        }
    }

    // MARK: - Rows

    /// Joined rooms mapped for rows and the quick switcher.
    private var roomRows: [RoomRowData] {
        let state = mainViewRowsSignposter.beginInterval("mapRoomRows")
        let rows = client.rooms
            .filter { $0.membership == .join }
            .map { RoomRowData.from(room: $0, isMuted: client.isMuted(roomId: $0.roomId.value), client: client) }
        mainViewRowsSignposter.endInterval("mapRoomRows", state, "\(rows.count) rows")
        return rows
    }

    /// Joined spaces mapped for the rail.
    private var spaceRows: [RoomRowData] {
        client.spaces.map { RoomRowData.from(room: $0, isMuted: false, client: client) }
    }

    // MARK: - Space Rail

    private var showsSpaceRail: Bool {
        showSpaceRail && columnVisibility != .detailOnly
    }

    private var railWidth: CGFloat {
        showsSpaceRail ? SpaceRail.width : 0
    }

    private var spaceRailView: some View {
        SpaceRail(
            spaces: spaceRows,
            rooms: roomRows,
            spaceChildren: client.spaceChildIds,
            selectedSpaceId: $selectedSpaceId,
            onSpaceTapped: {
                selectedRoomId = nil
            },
            onCreateSpace: {
                appActions.showCreateSpace = true
            },
            onLeaveSpace: { space in
                Task {
                    do {
                        try await client.leaveRoom(id: space.roomId)
                    } catch {
                        errorReporter.report(.roomLeaveFailed(error.localizedDescription))
                    }
                }
            }
        )
    }

    // MARK: - Sidebar

    private var sidebarColumn: some View {
        RoomListView(
            selectedRoomId: $selectedRoomId,
            selectedSpaceId: $selectedSpaceId,
            showsAllRoomsSearch: searchModel.isActive,
            isAllRoomsSearch: searchModel.scope == .allRooms,
            showsToolbarActions: columnVisibility != .detailOnly,
            onAllRoomsSearch: {
                searchModel.errorReporter = errorReporter
                searchModel.selectAllRooms(client: client, roomId: selectedRoomId)
            },
            onSelectedRoomReselected: {
                searchModel.errorReporter = errorReporter
                searchModel.selectedRoomChanged(client: client, roomId: selectedRoomId)
            }
        )
        .searchable(
            text: $searchModel.searchText,
            placement: .sidebar,
            prompt: "Search")
        .searchFocused($isSearchFocused)
        .environment(\.hasSpaceRail, showsSpaceRail)
    }

    // MARK: - Detail

    /// The currently selected room, if any.
    private var currentRoom: RelayRoom? {
        guard let selectedRoomId else { return nil }
        return client.rooms.first { $0.roomId.value == selectedRoomId }
            ?? client.invitedRooms.first { $0.roomId.value == selectedRoomId }
    }

    private func updateInviteTarget() {
        if let room = currentRoom, room.membership == .join {
            appActions.inviteTargetRoomId = room.roomId.value
        } else if let selectedSpaceId,
                  client.spaces.contains(where: { $0.roomId.value == selectedSpaceId }) {
            appActions.inviteTargetRoomId = selectedSpaceId
        } else {
            appActions.inviteTargetRoomId = nil
        }
    }

    private func inviteDestinationName(for roomId: String) -> String {
        if let room = client.rooms.first(where: { $0.roomId.value == roomId }) {
            return room.displayName
        }
        if let space = client.spaces.first(where: { $0.roomId.value == roomId }) {
            return space.displayName
        }
        return "Room"
    }

    @ViewBuilder
    private var detailContent: some View {
        if searchModel.isActive {
            if searchModel.scope == .room, selectedRoomId == nil {
                ContentUnavailableView(
                    "Choose a Search Scope",
                    systemImage: "text.magnifyingglass",
                    description: Text("Select a room or choose All Rooms in the sidebar."))
            } else {
                SearchResultsList(
                    searchModel: searchModel,
                    roomName: currentRoom?.displayName,
                    onMessageSelected: { roomId, eventId in
                        searchModel.dismiss()
                        isSearchFocused = false
                        selectedRoomId = roomId
                        Task {
                            try? await Task.sleep(for: .milliseconds(300))
                            focusedMessageId = eventId
                        }
                    },
                    onSearchMore: {
                        searchModel.errorReporter = errorReporter
                        searchModel.searchMoreOnServer(
                            client: client, roomId: selectedRoomId)
                    })
            }
        } else if let room = currentRoom, room.membership == .invite {
            inviteCard(for: room)
        } else if let room = currentRoom {
            timelineView(for: room)
                .id(room.roomId.value)
        } else if let selectedSpaceId, let space = client.spaces.first(where: {
            $0.roomId.value == selectedSpaceId
        }) {
            SpaceDetailView(
                spaceId: selectedSpaceId,
                spaceSummary: RoomRowData.from(room: space, isMuted: false),
                selectedRoomId: $selectedRoomId,
                onOpenSettings: {
                    inspectorTab = .general
                    showInspector.toggle()
                }
            )
        } else {
            ContentUnavailableView(
                "No Conversation Selected",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("Pick a room from the sidebar to start chatting.")
            )
        }
    }

    /// What the inspector is currently showing details for.
    private enum InspectorTarget {
        case room(String)
        case space(String)
    }

    /// The inspector's subject, or `nil` where the detail column has nothing
    /// to inspect (search results, invites, empty state).
    private var inspectorTarget: InspectorTarget? {
        guard !searchModel.isActive else { return nil }
        if let room = currentRoom {
            return room.membership == .invite ? nil : .room(room.roomId.value)
        }
        if let selectedSpaceId,
            client.spaces.contains(where: { $0.roomId.value == selectedSpaceId })
        {
            return .space(selectedSpaceId)
        }
        return nil
    }

    private var inspectorPresented: Binding<Bool> {
        Binding(
            get: { showInspector && inspectorTarget != nil },
            set: { showInspector = $0 })
    }

    @ViewBuilder
    private var inspectorContent: some View {
        switch inspectorTarget {
        case .room(let roomId):
            inspectorPanel(roomId: roomId)
                .id(roomId)
        case .space(let spaceId):
            spaceInspectorPanel(spaceId: spaceId)
                .id(spaceId)
        case nil:
            EmptyView()
        }
    }

    /// The inspector panel for the selected room.
    @ViewBuilder
    private func inspectorPanel(roomId: String) -> some View {
        TimelineInspectorView(
            roomId: roomId,
            selectedProfile: $inspectorProfile,
            initialTab: $inspectorTab,
            selectedTab: $inspectorSelectedTab,
            onMessageUser: messageUser,
            onScrollToMessage: { [self] eventId in
                focusedMessageId = eventId
            }
        )
    }

    /// The inspector panel for the selected space.
    @ViewBuilder
    private func spaceInspectorPanel(spaceId: String) -> some View {
        TimelineInspectorView(
            roomId: spaceId,
            context: .space,
            selectedProfile: $inspectorProfile,
            initialTab: $inspectorTab,
            selectedTab: $inspectorSelectedTab,
            onMessageUser: messageUser
        )
    }

    /// Opens (or creates) a DM with the given user, selects it, and
    /// closes the inspector.
    private func messageUser(_ userId: String) {
        Task {
            do {
                selectedRoomId = try await client.createDirectMessage(userId: userId)
                showInspector = false
            } catch {
                errorReporter.report(.dmCreationFailed(error.localizedDescription))
            }
        }
    }

    /// Inline invite card. The full room preview returns with the
    /// directory UI.
    private func inviteCard(for room: RelayRoom) -> some View {
        let invite = InviteRowData.from(room: room)
        let isDirectInvite =
            room.localUserId.flatMap { room.memberDetails[$0]?.isDirect } == true
            || invite.inviterUserId == invite.name
        let commonRooms: [RelayRoom] = {
            guard isDirectInvite, let inviterId = room.inviterId else { return [] }
            return client.rooms
                .filter {
                    $0.membership == .join
                        && !$0.isSpace
                        && $0.memberDetails[inviterId]?.membership == .join
                }
                .sorted {
                    $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
                }
        }()
        return VStack(spacing: 24) {
            Spacer()
            AvatarView(name: invite.name, mxcURL: invite.avatarURL, size: 80)
            VStack(spacing: 4) {
                if let inviterUserId = invite.inviterUserId, isDirectInvite {
                    // DM invite: the room name is just the peer, so show the
                    // peer's name and Matrix ID instead of an "Invited by" line.
                    Text(invite.inviterName ?? invite.name)
                        .font(.title)
                        .bold()
                    Text(inviterUserId)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text(invite.name)
                        .font(.title)
                        .bold()
                    if let inviterName = invite.inviterName {
                        Text("Invited by \(inviterName)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if !commonRooms.isEmpty {
                VStack(alignment: .center, spacing: 8) {
                    Label("Rooms in common", systemImage: "person.2")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(commonRooms) { commonRoom in
                                Text(commonRoom.displayName)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(.background, in: RoundedRectangle(cornerRadius: 6))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 6)
                                            .strokeBorder(.quaternary, lineWidth: 1)
                                    }
                            }
                        }
                    }
                    .defaultScrollAnchor(.center, for: .alignment)
                    .scrollIndicators(.hidden)
                }
                .frame(maxWidth: 360, alignment: .center)
            }
            HStack(spacing: 12) {
                Button("Decline", role: .destructive) {
                    declineInvite(roomId: invite.roomId)
                }
                .controlSize(.large)
                Button("Accept & Join") {
                    acceptInvite(roomId: invite.roomId)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The timeline for the selected room, backed by a per-room view model
    /// built when the selection changes.
    @ViewBuilder
    private func timelineView(for room: RelayRoom) -> some View {
        if let timelineViewModel, timelineViewModel.roomId == room.roomId.value {
            TimelineView(
                roomId: room.roomId.value,
                roomName: room.displayName,
                roomAvatarURL: room.avatarURL?.value,
                viewModel: timelineViewModel,
                focusedMessageId: $focusedMessageId,
                onUserTap: { [self] profile in
                    inspectorProfile = profile
                    showInspector = true
                },
                onRoomTap: { [self] identifier in handleRoomTap(identifier) }
            )
            .id(room.roomId.value)
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task(id: room.roomId.value) {
                    timelineViewModel = client.makeTimelineViewModel(
                        roomId: room.roomId.value)
                }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var windowToolbarContent: some ToolbarContent {
        if columnVisibility == .detailOnly {
            ToolbarItem(placement: .navigation) {
                Button("Toggle Sidebar", systemImage: "sidebar.left") {
                    withAnimation {
                        columnVisibility = .all
                    }
                }
            }
            RoomListToolbarActions(placement: .navigation)
        }
        if let room = currentRoom, room.membership == .invite {
            ToolbarItem(placement: .navigation) {
                Button("Back", systemImage: "chevron.left") {
                    self.selectedRoomId = nil
                }
                .help("Back to Room List")
            }
            ToolbarItem(placement: .secondaryAction) {
                inviteToolbarCapsule(for: room)
            }
        } else if let room = currentRoom, room.membership == .join {
            ToolbarItem(placement: .principal) {
                toolbarTitleCapsule
            }
            .visibilityPriority(.high)
            ToolbarItem(placement: .primaryAction) {
                let callButton = CallButtonState(callAvailability, serverName: homeserverName)
                let choice = callJoinChoice
                let defaultIntent = choice.defaultIntent(preferring: preferredCallIntent)
                Group {
                    if let explanation = callButton.explanation {
                        // Calls can't be made here: clicking explains why
                        // instead of offering media choices.
                        Button(
                            choice.title(for: defaultIntent),
                            systemImage: CallJoinChoice.systemImage(for: defaultIntent)
                        ) {
                            isShowingCallExplanation = true
                        }
                        .popover(isPresented: $isShowingCallExplanation, arrowEdge: .bottom) {
                            CallUnavailableView(explanation: explanation)
                        }
                    } else {
                        // MSC4196 consent: the button says whether the camera
                        // will be on; the menu offers the other choice.
                        Menu {
                            ForEach([CallApplication.Intent.video, .audio], id: \.self) { intent in
                                Button(choice.title(for: intent), systemImage: CallJoinChoice.systemImage(for: intent)) {
                                    requestCall(in: room, intent: intent, action: callButton.action)
                                }
                            }
                        } label: {
                            Label(
                                choice.title(for: defaultIntent),
                                systemImage: CallJoinChoice.systemImage(for: defaultIntent))
                        } primaryAction: {
                            requestCall(in: room, intent: defaultIntent, action: callButton.action)
                        }
                    }
                }
                .help(callButton.action == .start ? choice.title(for: defaultIntent) : callButton.help)
                .disabled(!callButton.isEnabled
                    || callManager.hasActiveCall || callManager.isPreparingCredentials)
                .confirmationDialog(
                    "Enable calls in this room?",
                    isPresented: Binding(
                        get: { pendingCallIntent != nil },
                        set: { if !$0 { pendingCallIntent = nil } }),
                    presenting: pendingCallIntent
                ) { intent in
                    Button("Enable Calls and Start") { enableCallsAndStart(in: room, intent: intent) }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("Everyone in this room will be able to start and join calls.")
                }
            }
        } else if currentRoom != nil {
            ToolbarItem(placement: .principal) {
                toolbarTitleCapsule
            }
            .visibilityPriority(.high)
        }
    }

    /// Re-check availability when the room changes, when something calls
    /// depend on changes in it (slot, power levels, encryption, membership,
    /// call members), or when the server's call support changes.
    private var callAvailabilityKey: String? {
        guard let id = currentRoom?.roomId.value else { return nil }
        return "\(id)#\(client.callStateRevisions[id] ?? 0)#\(client.rtcSupportRevision)"
    }

    private func requestCall(
        in room: RelayRoom, intent: CallApplication.Intent, action: CallButtonState.Action
    ) {
        switch action {
        case .start: startCall(in: room, intent: intent)
        case .enableThenStart: pendingCallIntent = intent
        case .explain: isShowingCallExplanation = true
        case .checking: break
        }
    }

    /// The File menu's call commands for the selected room: enabled when
    /// the Call button is, with the same titles.
    private var callCommandTitles: CallCommandTitles? {
        guard let room = currentRoom, room.membership == .join,
              CallButtonState(callAvailability).isEnabled,
              !callManager.hasActiveCall, !callManager.isPreparingCredentials
        else { return nil }
        return CallCommandTitles(
            video: callJoinChoice.title(for: .video), audio: callJoinChoice.title(for: .audio))
    }

    /// The signed-in user's homeserver, named when it can't make calls.
    private var homeserverName: String? {
        client.userId().flatMap { UserId(unchecked: $0).serverName }
    }

    private func startCall(in room: RelayRoom, intent: CallApplication.Intent) {
        Task {
            await callManager.startCall(
                roomId: room.roomId.value,
                intent: intent,
                client: client,
                openWindow: openWindow,
                errorReporter: errorReporter)
        }
    }

    private func enableCallsAndStart(in room: RelayRoom, intent: CallApplication.Intent) {
        Task {
            do {
                try await client.openCallSlot(roomId: room.roomId.value)
                callAvailability = await client.callAvailability(roomId: room.roomId.value)
            } catch {
                errorReporter.report(.callFailed(error.localizedDescription))
                return
            }
            startCall(in: room, intent: intent)
        }
    }

    private var toolbarTitleCapsule: some View {
        GlassEffectContainer {
            HStack(spacing: 8) {
                Button {
                    showInspector.toggle()
                } label: {
                    ToolbarRoomLabel(
                        room: currentRoom,
                        showingInspector: showInspector
                    )
                }
                .help(showInspector ? "Hide Inspector" : "Show Inspector")
            }
        }
    }

    private func inviteToolbarCapsule(for room: RelayRoom) -> some View {
        HStack(spacing: 0) {
            AvatarView(
                name: room.displayName,
                mxcURL: room.avatarURL?.value,
                size: 28)
            .padding(.leading, 4)
            Text(room.displayName)
                .font(.title3)
                .fontWeight(.semibold)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
        }
    }

    // MARK: - Deep Link Handling

    /// Handles an incoming ``MatrixURI`` deep link by navigating to the referenced entity.
    private func handleDeepLink(_ uri: MatrixURI) {
        client.pendingDeepLink = nil

        switch uri {
        case .room(let alias, _), .roomId(let alias, _):
            handleRoomTap(alias)
        case .event(let roomId, let eventId, _):
            if handleRoomTap(roomId) {
                focusedMessageId = eventId
            }
        case .user:
            // User deep links have no destination in the main view.
            break
        }
    }

    // MARK: - Room Link Handling

    /// Handles a tap on a `matrix.to` room link.
    ///
    /// Joined rooms are selected directly; other rooms open the join sheet
    /// with the tapped ID or alias.
    @discardableResult
    private func handleRoomTap(_ identifier: String) -> Bool {
        if let joined = client.rooms.first(where: {
            $0.membership == .join
                && ($0.roomId.value == identifier
                    || $0.canonicalAlias == identifier
                    || $0.altAliases.contains(identifier))
        }) {
            selectedRoomId = joined.roomId.value
            return true
        }

        joinRoomIdentifier = identifier
        appActions.showJoinRoom = true
        return false
    }

    // MARK: - Invite Actions

    /// Accepts an invitation and keeps the room selected so the detail
    /// transitions once the membership changes to `.joined`.
    private func acceptInvite(roomId: String) {
        Task {
            do {
                try await client.acceptInvite(roomId: roomId)
            } catch {
                errorReporter.report(.roomJoinFailed(error.localizedDescription))
            }
        }
    }

    /// Declines an invitation and deselects the room.
    private func declineInvite(roomId: String) {
        selectedRoomId = nil
        Task {
            do {
                try await client.declineInvite(roomId: roomId)
            } catch {
                errorReporter.report(.roomLeaveFailed(error.localizedDescription))
            }
        }
    }
}

private struct ToolbarRoomLabel: View {
    let room: RelayRoom?
    let showingInspector: Bool

    @Environment(\.controlSize) private var controlSize

    private var avatarSize: CGFloat {
        controlSize == .regular ? 36 : 28
    }

    var body: some View {
        HStack(spacing: 0) {
            if let room {
                AvatarView(
                    name: room.displayName,
                    mxcURL: room.avatarURL?.value,
                    size: avatarSize)
                .fixedSize()

                Text(room.displayName)
                    .font(.title3)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 280)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)

                Image(systemName: showingInspector ? "xmark" : "chevron.right")
                    .font(.system(size: 12, weight: showingInspector ? .bold : .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 6)
            }
        }
        .contentShape(.capsule)
    }
}

#Preview {
    MainView()
        .environment(PreviewFixtures.previewClient())
        .environment(AppActions())
        .frame(width: 900, height: 600)
}
