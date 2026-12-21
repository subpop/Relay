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
import os
import SwiftUI

/// The sidebar list of joined rooms with unread indicators and swipe-to-leave.
///
/// Pending invite rows appear at the top of the list, above joined rooms.
struct RoomListView: View {
    @Environment(RelayClient.self) private var client
    @Environment(AppActions.self) private var appActions
    @Environment(\.errorReporter) private var errorReporter
    @Binding var selectedRoomId: String?
    @Binding var selectedSpaceId: String?
    let showsAllRoomsSearch: Bool
    let isAllRoomsSearch: Bool
    let showsToolbarActions: Bool
    let onAllRoomsSearch: () -> Void
    let onSelectedRoomReselected: () -> Void

    private static let allRoomsSelectionID = "\u{0}allRoomsSearch"
    @AppStorage("roomSortOrder") private var sortOrder: RoomSortOrder = .lastMessage
    @AppStorage("roomSortDirection") private var sortDirection: RoomSortDirection = .descending
    @AppStorage("roomTypeFilter") private var typeFilter: RoomTypeFilter = .all
    @AppStorage("showArchivedRooms") private var showArchivedRooms = false
    @AppStorage("showUnreadRoomsOnly") private var showUnreadOnly = false
    @State private var roomToLeave: RoomRowData?
    @State private var showLeaveConfirmation = false
    @State private var inviteToDecline: InviteRowData?
    @State private var showDeclineConfirmation = false
    @State private var measuredWidth: CGFloat = 0
    @State private var pendingWidth: CGFloat?
    @State private var isListScrolling = false
    @State private var hasMeasuredWidthOnce = false

    private var listSelection: Binding<String?> {
        Binding(
            get: {
                isAllRoomsSearch ? Self.allRoomsSelectionID : selectedRoomId
            },
            set: { selection in
                if isAllRoomsSearch, selection == nil { return }
                guard selection == Self.allRoomsSelectionID else {
                    if isAllRoomsSearch, selection == selectedRoomId {
                        onSelectedRoomReselected()
                    }
                    selectedRoomId = selection
                    return
                }
                onAllRoomsSearch()
            })
    }

    var body: some View {
        // Compute filtered results once per body evaluation to avoid
        // redundant filter + O(n log n) sort passes. Previously each
        // access to pinnedRooms / unpinnedRooms recomputed filteredRooms.
        let invites = pendingInvites
        let filtered = filteredRooms
        let favorites = filtered.filter(\.isFavourite)
        let muted = filtered.filter { !$0.isFavourite && $0.isMuted }
        let roomsAndDMs = filtered.filter { !$0.isFavourite && !$0.isMuted }
        let showsRoomsAndDMsTitle: Bool = !invites.isEmpty || !favorites.isEmpty || !muted.isEmpty

        List(selection: listSelection) {
            if showsAllRoomsSearch {
                AllRoomsSearchRow()
                    .tag(Self.allRoomsSelectionID)
            }

            if !invites.isEmpty {
                InviteSection(
                    invites: invites,
                    onAccept: acceptInvite,
                    onDecline: confirmDecline
                )
            }

            if !favorites.isEmpty {
                JoinedRoomsSection(
                    title: "Favorites",
                    rooms: favorites,
                    onToggleFavourite: toggleFavourite,
                    onMarkAsRead: markAsRead,
                    onLeave: confirmLeave
                )
            }

            JoinedRoomsSection(
                title: "Rooms & DMs",
                showsTitle: showsRoomsAndDMsTitle,
                rooms: roomsAndDMs,
                onToggleFavourite: toggleFavourite,
                onMarkAsRead: markAsRead,
                onLeave: confirmLeave
            )

            if !muted.isEmpty {
                JoinedRoomsSection(
                    title: "Muted Rooms",
                    rooms: muted,
                    onToggleFavourite: toggleFavourite,
                    onMarkAsRead: markAsRead,
                    onLeave: confirmLeave
                )
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newValue in
            commitOrDeferWidth(newValue)
        }
        .onScrollPhaseChange { _, newPhase in
            updateScrolling(for: newPhase)
        }
        .environment(\.roomListMeasuredWidth, measuredWidth)
        .animation(.default, value: favorites.map(\.id))
        .animation(.default, value: roomsAndDMs.map(\.id))
        .animation(.default, value: muted.map(\.id))
        .animation(.default, value: invites.map(\.id))
        .focusSection()
        .onChange(of: appActions.leaveRoomRequest) { _, roomId in
            guard let roomId else { return }
            appActions.leaveRoomRequest = nil
            guard let room = client.rooms.first(where: {
                $0.roomId.value == roomId && $0.membership == .join
            }) else { return }
            confirmLeave(RoomRowData.from(
                room: room,
                isMuted: client.isMuted(roomId: roomId),
                client: client
            ))
        }
        .toolbar {
            if showsToolbarActions {
                RoomListToolbarActions(placement: .automatic)
            }
        }
        .overlay {
            RoomListEmptyOverlay()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            RoomListBanners()
        }
        .alert("Leave Room", isPresented: $showLeaveConfirmation, presenting: roomToLeave) { room in
            Button("Cancel", role: .cancel) {}
            Button("Leave", role: .destructive, action: { leaveRoom(room) })
        } message: { room in
            Text("Are you sure you want to leave \"\(room.name)\"? You'll need to be re-invited or rejoin manually.")
        }
        .alert("Decline Invitation", isPresented: $showDeclineConfirmation, presenting: inviteToDecline) { invite in
            Button("Cancel", role: .cancel) {}
            Button("Decline", role: .destructive, action: { declineInvite(invite) })
        } message: { invite in
            Text("Decline the invitation to \"\(invite.name)\"? You'll need to be re-invited to join later.")
        }
    }
}

struct RoomListToolbarActions: ToolbarContent {
    let placement: ToolbarItemPlacement
    @Environment(AppActions.self) private var appActions
    @AppStorage("roomSortOrder") private var sortOrder: RoomSortOrder = .lastMessage
    @AppStorage("roomSortDirection") private var sortDirection: RoomSortDirection = .descending
    @AppStorage("roomTypeFilter") private var typeFilter: RoomTypeFilter = .all
    @AppStorage("showArchivedRooms") private var showArchivedRooms = false
    @AppStorage("showUnreadRoomsOnly") private var showUnreadOnly = false

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: placement) {
            browseRoomsButton
            sortMenu
        }
    }

    // MARK: - Browse Rooms

    private var browseRoomsButton: some View {
        Menu {
            Button("Create Room\u{2026}") {
                appActions.showCreateRoom = true
            }
            Button("Create Direct Message\u{2026}") {
                appActions.showCreateDirectMessage = true
            }
            Button("Join Room\u{2026}") {
                appActions.showJoinRoom = true
            }
            Divider()
            Button("Browse Rooms\u{2026}") {
                appActions.showBrowseRooms = true
            }
        } label: {
            Label("Browse Rooms", systemImage: "plus.bubble")
        }
        .help("Browse Rooms")
    }

    // MARK: - Sort Menu

    private var sortMenu: some View {
        Menu {
            Section("Sort By") {
                ForEach(RoomSortOrder.allCases, id: \.self) { order in
                    Toggle(isOn: Binding(
                        get: { sortOrder == order },
                        set: { isOn in
                            if isOn {
                                withAnimation { sortOrder = order }
                            }
                        }
                    )) {
                        Label(order.label, systemImage: order.icon)
                    }
                }
            }

            Section("Order") {
                Toggle(isOn: Binding(
                    get: { sortDirection == .ascending },
                    set: { _ in withAnimation { sortDirection = .ascending } }
                )) {
                    Label("Ascending", systemImage: "arrow.up")
                }

                Toggle(isOn: Binding(
                    get: { sortDirection == .descending },
                    set: { _ in withAnimation { sortDirection = .descending } }
                )) {
                    Label("Descending", systemImage: "arrow.down")
                }
            }

            Section("Show") {
                ForEach(RoomTypeFilter.allCases, id: \.self) { filter in
                    Toggle(isOn: Binding(
                        get: { typeFilter == filter },
                        set: { isOn in
                            if isOn {
                                withAnimation { typeFilter = filter }
                            }
                        }
                    )) {
                        Label(filter.label, systemImage: filter.icon)
                    }
                }
            }

            Section {
                Toggle(isOn: $showUnreadOnly.animation()) {
                    Label("Unread Only", systemImage: "circlebadge")
                }
            }

            Section {
                Toggle(isOn: $showArchivedRooms.animation()) {
                    Label("Archived Rooms", systemImage: "archivebox")
                }
            }
        } label: {
            Label("Sort and Filter", systemImage: "line.3.horizontal.decrease")
        }
        .menuIndicator(.hidden)
    }
}

/// The pending invites section, with accept/decline swipe actions.
private struct InviteSection: View {
    let invites: [InviteRowData]
    let onAccept: (InviteRowData) -> Void
    let onDecline: (InviteRowData) -> Void

    var body: some View {
        Section {
            ForEach(invites) { invite in
                InviteListRow(
                    room: invite,
                    onAccept: { onAccept(invite) },
                    onDecline: { onDecline(invite) }
                )
                .tag(invite.id)
                .swipeActions(edge: .trailing) {
                    Button("Decline", systemImage: "xmark", role: .destructive) {
                        onDecline(invite)
                    }
                    Button("Accept", systemImage: "checkmark") {
                        onAccept(invite)
                    }
                }
            }
        } header: {
            Text("Invites")
        }
    }
}

/// A titled section of joined rooms.
private struct JoinedRoomsSection: View {
    let title: LocalizedStringKey
    var showsTitle = true
    let rooms: [RoomRowData]
    let onToggleFavourite: (RoomRowData) -> Void
    let onMarkAsRead: (RoomRowData) -> Void
    let onLeave: (RoomRowData) -> Void

    var body: some View {
        Section {
            ForEach(rooms) { room in
                JoinedRoomListRow(
                    room: room,
                    onToggleFavourite: { onToggleFavourite(room) },
                    onMarkAsRead: { onMarkAsRead(room) },
                    onLeave: { onLeave(room) }
                )
                .tag(room.id)
            }
        } header: {
            if showsTitle {
                Text(title)
            }
        }
    }
}

/// The placeholder shown over the list while there are no rooms to display.
private struct RoomListEmptyOverlay: View {
    @Environment(RelayClient.self) private var client

    var body: some View {
        if client.rooms.isEmpty {
            if client.hasLoadedRooms {
                ContentUnavailableView(
                    "No Rooms",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("Join a room to start chatting.")
                )
            } else {
                ProgressView("Syncing...")
            }
        }
    }
}

/// The status banners pinned to the bottom of the list.
private struct RoomListBanners: View {
    var body: some View {
        VStack(spacing: 0) {
            OfflineBanner()
            SessionVerificationBanner()
            KeyRestoreBanner()
        }
    }
}

/// A joined room row with its swipe-to-leave action and favorite/leave context menu.
private struct JoinedRoomListRow: View {
    let room: RoomRowData
    let onToggleFavourite: () -> Void
    let onMarkAsRead: () -> Void
    let onLeave: () -> Void

    var body: some View {
        RoomListRow(room: room)
            .swipeActions(edge: .leading) {
                Button("Read", systemImage: "envelope.open", action: onMarkAsRead)
                    .tint(.blue)
            }
            .swipeActions(edge: .trailing) {
                Button("Leave", systemImage: "door.right.hand.open", role: .destructive, action: onLeave)
            }
            .contextMenu {
                Button(
                    room.isFavourite ? "Unfavorite" : "Favorite",
                    systemImage: room.isFavourite ? "star.slash" : "star",
                    action: onToggleFavourite
                )
                Button("Mark as Read", action: onMarkAsRead)
                Divider()
                Button("Leave", systemImage: "door.right.hand.open", role: .destructive, action: onLeave)
            }
    }
}

private struct AllRoomsSearchRow: View {
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 48, height: 48)
                .background(.quaternary, in: Circle())

            Text("All Rooms")
                .font(.headline)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.vertical, 8)
        .contentShape(.rect)
    }
}

// MARK: - Actions

extension RoomListView {
    private func confirmLeave(_ room: RoomRowData) {
        roomToLeave = room
        showLeaveConfirmation = true
    }

    private func leaveRoom(_ room: RoomRowData) {
        if selectedRoomId == room.id {
            selectedRoomId = nil
        }
        Task {
            do {
                try await client.leaveRoom(id: room.id)
            } catch {
                errorReporter.report(.roomLeaveFailed(error.localizedDescription))
            }
        }
    }

    private func acceptInvite(_ invite: InviteRowData) {
        Task {
            do {
                let joined = try await client.acceptInvite(roomId: invite.id)
                selectedRoomId = joined.value
            } catch {
                errorReporter.report(.roomJoinFailed(error.localizedDescription))
            }
        }
    }

    private func toggleFavourite(_ room: RoomRowData) {
        Task {
            do {
                try await client.setFavourite(roomId: room.id, isFavourite: !room.isFavourite)
            } catch {
                errorReporter.report(.favouriteFailed(error.localizedDescription))
            }
        }
    }

    private func markAsRead(_ room: RoomRowData) {
        Task {
            await client.markAsRead(roomId: room.id)
        }
    }

    private func confirmDecline(_ invite: InviteRowData) {
        inviteToDecline = invite
        showDeclineConfirmation = true
    }

    private func declineInvite(_ invite: InviteRowData) {
        Task {
            do {
                try await client.declineInvite(roomId: invite.id)
            } catch {
                errorReporter.report(.roomLeaveFailed(error.localizedDescription))
            }
        }
    }
}

// MARK: - Width Measurement

extension RoomListView {
    /// Commits a newly measured list width immediately, except while the
    /// list is actively being scrolled — including fast scrollbar-drag
    /// scrolling, where a tracked `NSScroller` can transiently perturb the
    /// measured width right at a row's compact/full breakpoint. A deferred
    /// width is flushed the instant scrolling settles (see
    /// `onScrollPhaseChange` in ``body``). The first measurement always
    /// commits immediately so the initial layout isn't delayed.
    private func updateScrolling(for newPhase: ScrollPhase) {
        Task { @MainActor in
            isListScrolling = newPhase == .interacting || newPhase == .decelerating
            if !isListScrolling, let pendingWidth {
                measuredWidth = pendingWidth
                self.pendingWidth = nil
            }
        }
    }

    private func commitOrDeferWidth(_ newValue: CGFloat) {
        guard hasMeasuredWidthOnce, isListScrolling else {
            hasMeasuredWidthOnce = true
            pendingWidth = nil
            measuredWidth = newValue
            return
        }
        pendingWidth = newValue
    }
}

// MARK: - Filtering & Sorting

extension RoomListView {
    /// Rooms with a pending invitation, shown at the top of the sidebar.
    fileprivate var pendingInvites: [InviteRowData] {
        client.invitedRooms.map(InviteRowData.from)
    }

    private static let perfSignposter = OSSignposter(
        subsystem: "app.subpop.Relay.performance",
        category: "RoomList"
    )

    /// All joined rooms with the current space, type, search filter, and sort applied.
    private var filteredRooms: [RoomRowData] {
        let state = Self.perfSignposter.beginInterval(
            "filterRooms" as StaticString,
            "\(client.rooms.count) total"
        )
        var rooms = client.rooms
            .filter { $0.membership == .join }
            .map { RoomRowData.from(room: $0, isMuted: client.isMuted(roomId: $0.roomId.value), client: client) }

        // Apply space filter: rooms anywhere in the selected space's
        // hierarchy (direct children, subspaces, and deeper), not just
        // direct children — a space's own children are usually
        // subspaces, so a direct match renders empty.
        if let selectedSpaceId {
            let contained = client.descendantRoomIds(
                of: RoomId(unchecked: selectedSpaceId))
            rooms = rooms.filter { contained.contains($0.roomId) }
        }

        // Spaces never render as rows: they live in the rail (when
        // joined) and the space detail.
        rooms = rooms.filter { !$0.isSpace }

        // Apply type filter.
        switch typeFilter {
        case .all:
            break
        case .rooms:
            rooms = rooms.filter { !$0.isDirect }
        case .directMessages:
            rooms = rooms.filter { $0.isDirect }
        }

        // Limit to rooms with unread messages. The selected room always stays
        // visible: opening it clears its unread count, and it shouldn't vanish
        // from under the user.
        if showUnreadOnly {
            rooms = rooms.filter { $0.notificationCount > 0 || $0.id == selectedRoomId }
        }

        // Exclude tombstoned (upgraded) rooms unless the user has opted
        // to see archived rooms.
        if !showArchivedRooms {
            rooms = rooms.filter { !$0.isArchived }
        }

        // Apply sort.
        rooms.sort(by: roomComparator)

        Self.perfSignposter.endInterval(
            "filterRooms" as StaticString,
            state,
            "\(rooms.count) after filter+sort"
        )
        return rooms
    }



    /// A reusable comparator for sorting rooms by the current sort settings.
    ///
    /// Rooms without a cached timestamp always sort after rooms with one,
    /// in either direction: treating a missing timestamp as equal (the
    /// old behavior) violates strict weak ordering and scrambles the list
    /// whenever timestamped and untimestamped rooms mix.
    private var roomComparator: (RoomRowData, RoomRowData) -> Bool {
        { lhs, rhs in
            if lhs.isPendingJoin != rhs.isPendingJoin {
                return lhs.isPendingJoin
            }
            switch sortOrder {
            case .lastMessage:
                switch (lhs.lastMessageTimestamp, rhs.lastMessageTimestamp) {
                // swiftlint:disable:next identifier_name
                case (.some(let l), .some(let r)):
                    let result: ComparisonResult = l < r ? .orderedAscending : (l > r ? .orderedDescending : .orderedSame)
                    return sortDirection == .ascending
                        ? result == .orderedAscending
                        : result == .orderedDescending
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                case (.none, .none):
                    return false
                }
            case .name:
                let result = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                return sortDirection == .ascending
                    ? result == .orderedAscending
                    : result == .orderedDescending
            }
        }
    }
}

// MARK: - Previews

#Preview("Room Rows") {
    @Previewable @State var sel: String?
    @Previewable @State var space: String?
    RoomListView(
        selectedRoomId: $sel,
        selectedSpaceId: $space,
        showsAllRoomsSearch: false,
        isAllRoomsSearch: false,
        showsToolbarActions: true,
        onAllRoomsSearch: {},
        onSelectedRoomReselected: {}
    )
    .environment(PreviewFixtures.previewClient())
    .environment(AppActions())
    .frame(width: 300, height: 400)
}

#Preview("Empty State") {
    RoomListView(
        selectedRoomId: .constant(nil),
        selectedSpaceId: .constant(nil),
        showsAllRoomsSearch: false,
        isAllRoomsSearch: false,
        showsToolbarActions: true,
        onAllRoomsSearch: {},
        onSelectedRoomReselected: {}
    )
    .environment(PreviewFixtures.previewClient())
    .environment(AppActions())
    .frame(width: 300, height: 400)
}

#Preview("All Rooms Search") {
    @Previewable @State var selectedRoomId: String?
    @Previewable @State var selectedSpaceId: String?

    RoomListView(
        selectedRoomId: $selectedRoomId,
        selectedSpaceId: $selectedSpaceId,
        showsAllRoomsSearch: true,
        isAllRoomsSearch: true,
        showsToolbarActions: true,
        onAllRoomsSearch: {},
        onSelectedRoomReselected: {}
    )
    .environment(PreviewFixtures.previewClient())
    .environment(AppActions())
    .frame(width: 300, height: 400)
}
