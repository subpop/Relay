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
import SwiftUI
import UniformTypeIdentifiers

/// A lightweight transferable payload for dragging a member between role sections.
private struct MemberDragItem: Codable, Sendable, Transferable {
    let userId: String

    nonisolated static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .memberDragItem)
    }
}

extension UTType {
    nonisolated fileprivate static let memberDragItem = UTType(
        exportedAs: "com.anomaly.relay.member-drag-item"
    )
}

/// The Members tab of the timeline inspector, showing a searchable list of room members
/// grouped by role, with a slide-in detail panel when a member is selected. Administrators
/// can drag and drop members between role sections to promote or demote them. When the
/// user can invite, an action opens a sheet for inviting users by Matrix ID.
struct InspectorMembersTab: View {
    @Environment(\.errorReporter) private var errorReporter

    let viewModel: TimelineInspectorViewModel
    var context: InspectorContext = .room

    /// A profile selected externally (e.g. via a `matrix.to` user link tap).
    /// When set, the tab immediately shows the detail panel for this user and
    /// clears the binding so that navigating back returns to the member list.
    @Binding var selectedProfile: UserProfile?

    /// Called when the user taps the "Message" button on a member's detail panel.
    var onMessageUser: ((String) -> Void)?

    @State private var searchText = ""
    @State private var displayedProfile: UserProfile?
    @State private var isShowingInviteSheet = false


    private var filteredMembers: [RoomMemberDetails] {
        guard !searchText.isEmpty else { return viewModel.allMembers }
        return viewModel.allMembers.filter { member in
            member.resolvedName.localizedStandardContains(searchText)
        }
    }

    private var administrators: [RoomMemberDetails] {
        filteredMembers.filter { $0.role == .administrator }
    }

    private var moderators: [RoomMemberDetails] {
        filteredMembers.filter { $0.role == .moderator }
    }

    private var regularMembers: [RoomMemberDetails] {
        filteredMembers.filter { $0.role == .user }
    }

    private var canEditRoles: Bool {
        viewModel.permissions?.canChangePermissions ?? false
    }

    private var canKick: Bool {
        viewModel.permissions?.canKick ?? false
    }

    private var canBan: Bool {
        viewModel.permissions?.canBan ?? false
    }

    private var canInvite: Bool {
        viewModel.permissions?.canInvite ?? false
    }

    private func isSelfMember(_ member: RoomMemberDetails) -> Bool {
        member.userId.value == viewModel.currentUserId
    }

    var body: some View {
        Group {
            if let profile = displayedProfile {
                MemberDetailPanel(
                    profile: profile,
                    roomId: viewModel.roomId,
                    canEditRoles: canEditRoles,
                    canKick: canKick,
                    canBan: canBan,
                    canUnban: canBan,
                    isBanned: viewModel.isBanned(profile.userId),
                    onRoleChange: { powerLevel in
                        try await viewModel.setMemberPowerLevel(
                            userId: profile.userId,
                            powerLevel: powerLevel
                        )
                        // Refresh the displayed profile with the updated role
                        if let updated = viewModel.allMembers.first(where: { $0.userId.value == profile.userId }) {
                            displayedProfile = UserProfile(member: updated)
                        }
                    },
                    onMessageTap: onMessageUser.map { handler in
                        { handler(profile.userId) }
                    },
                    onBack: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            displayedProfile = nil
                        }
                    },
                    onModerationAction: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            displayedProfile = nil
                        }
                        Task { await viewModel.loadAllMembers() }
                    }
                )
            } else {
                memberList
            }
        }
        .onAppear {
            consumeExternalProfile()
        }
        .onChange(of: selectedProfile) {
            consumeExternalProfile()
        }
        .task(id: displayedProfile) {
            // Re-resolve externally-selected profiles (e.g. a timeline
            // tap captured before the member's details arrived) against
            // the freshest member data, so the detail panel heals stale
            // snapshots instead of rendering them forever.
            guard let profile = displayedProfile else { return }
            let resolved = await viewModel.resolveProfile(profile)
            if resolved != profile, displayedProfile?.userId == profile.userId {
                displayedProfile = resolved
            }
        }
        .sheet(isPresented: $isShowingInviteSheet) {
            InviteUserSheet(
                roomId: viewModel.roomId,
                destinationName: viewModel.details?.name ?? (context == .space ? "Space" : "Room")
            )
        }
    }

    // MARK: - Member List

    private var memberList: some View {
        VStack(spacing: 0) {
            searchField

            Divider()

            ScrollView {
                LazyVStack(spacing: 0) {
                    roleSection(
                        title: "Administrators",
                        icon: "crown",
                        color: .orange,
                        members: administrators,
                        targetPowerLevel: 100
                    )

                    roleSection(
                        title: "Moderators",
                        icon: "shield.fill",
                        color: .blue,
                        members: moderators,
                        targetPowerLevel: 50
                    )

                    roleSection(
                        title: "Members",
                        icon: "person",
                        color: .secondary,
                        members: regularMembers,
                        targetPowerLevel: 0,
                        showsInviteButton: true
                    )
                }
                .padding(.vertical, 4)
            }

            if viewModel.isLoadingMembers {
                ProgressView()
                    .padding()
            }
        }
        .task {
            await viewModel.loadAllMembers()
        }
    }

    /// Consumes an externally-set ``selectedProfile`` by moving it into the
    /// local ``displayedProfile`` state and clearing the binding.
    private func consumeExternalProfile() {
        if let profile = selectedProfile {
            displayedProfile = profile
            selectedProfile = nil
        }
    }

    // MARK: - Search

    private var searchField: some View {
        HStack {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.tertiary)
            TextField("Filter members", text: $searchText)
                .textFieldStyle(.plain)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Role Sections

    @ViewBuilder
    private func roleSection(
        title: String,
        icon: String,
        color: Color,
        members: [RoomMemberDetails],
        targetPowerLevel: Int,
        showsInviteButton: Bool = false
    ) -> some View {
        if !members.isEmpty || canEditRoles || (showsInviteButton && canInvite) {
            roleSectionHeader(
                title: title,
                icon: icon,
                color: color,
                count: members.count,
                showsInviteButton: showsInviteButton
            )

            if members.isEmpty {
                if canEditRoles {
                    dropPlaceholder(color: color)
                        .dropDestination(for: MemberDragItem.self) { items, _ in
                            handleDrop(items, powerLevel: targetPowerLevel)
                        } isTargeted: { _ in }
                }
            } else {
                memberRows(members)
                    .dropDestination(for: MemberDragItem.self) { items, _ in
                        handleDrop(items, powerLevel: targetPowerLevel)
                    } isTargeted: { _ in }
            }
        }
    }

    private func roleSectionHeader(
        title: String,
        icon: String,
        color: Color,
        count: Int,
        showsInviteButton: Bool
    ) -> some View {
        HStack {
            Label("\(title) (\(count))", systemImage: icon)
                .font(.caption)
                .foregroundStyle(color)
            Spacer()
            if showsInviteButton && canInvite {
                Button {
                    isShowingInviteSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Invite a user")
                .accessibilityLabel("Invite a user")
            }
        }
        .padding(.horizontal)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    /// A placeholder drop target shown when a role section has no members.
    private func dropPlaceholder(color: Color) -> some View {
        RoundedRectangle(cornerRadius: 8)
            .strokeBorder(color.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [6, 3]))
            .frame(height: 36)
            .overlay {
                Text("Drop here")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal)
            .padding(.vertical, 4)
    }

    private func memberRows(_ members: [RoomMemberDetails]) -> some View {
        ForEach(
            members.enumerated(), id: \.element.id
        ) { index, member in
            if index > 0 {
                Divider().padding(.leading, 44)
            }
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    displayedProfile = UserProfile(member: member)
                }
            } label: {
                InspectorMemberRow(member: member)
                .padding(.horizontal)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .draggable(MemberDragItem(userId: member.userId.value)) {
                if canEditRoles, !isSelfMember(member), !member.isCreator {
                    InspectorMemberRow(member: member)
                        .padding(.horizontal)
                        .padding(.vertical, 6)
                        .frame(width: 240)
                        .background(.regularMaterial, in: .rect(cornerRadius: 8))
                } else {
                    EmptyView()
                }
            }
        }
    }

    // MARK: - Drag & Drop

    private func handleDrop(_ items: [MemberDragItem], powerLevel: Int) -> Bool {
        guard canEditRoles, let item = items.first else { return false }
        // Don't allow dropping self
        guard item.userId != viewModel.currentUserId else { return false }
        // Don't drop into the same role section
        if let member = viewModel.allMembers.first(where: { $0.userId.value == item.userId }) {
            let currentPowerLevel: Int = switch member.role {
            case .administrator: 100
            case .moderator: 50
            case .user: 0
            }
            guard currentPowerLevel != powerLevel else { return false }
        }
        Task {
            try? await viewModel.setMemberPowerLevel(
                userId: item.userId,
                powerLevel: powerLevel
            )
        }
        return true
    }

}

#Preview("Room") {
    InspectorMembersTab(viewModel: .preview(), selectedProfile: .constant(nil))
            .environment(PreviewFixtures.previewClient())
            .frame(width: 280, height: 600)
}

#Preview("Room (Admin)") {
    InspectorMembersTab(viewModel: .preview(asAdmin: true), selectedProfile: .constant(nil))
            .environment(PreviewFixtures.previewClient())
            .frame(width: 280, height: 600)
}

#Preview("Space") {
    InspectorMembersTab(
        viewModel: .preview(context: .space),
        context: .space,
        selectedProfile: .constant(nil)
    )
    .environment(PreviewFixtures.previewClient())
    .frame(width: 280, height: 600)
}
