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

/// The Security & Privacy tab of the timeline inspector, showing room access settings,
/// encryption status, and history visibility.
///
/// When the current user has sufficient power level, the join rule, history visibility,
/// guest access, and directory visibility become editable. Each section is gated by the corresponding
/// fine-grained permission from ``RoomPermissions``.
struct InspectorSecurityTab: View {
    let viewModel: TimelineInspectorViewModel

    @State private var isSaving = false
    @State private var isConfirmingCallsOff = false

    /// Directory visibility is a server-side setting that requires admin privileges.
    private var canEditVisibility: Bool { viewModel.isCurrentUserAdmin }
    private var canEditJoinRules: Bool { viewModel.canEditJoinRules }
    private var canEditHistoryVisibility: Bool { viewModel.canEditHistoryVisibility }
    private var canEditGuestAccess: Bool { viewModel.canEditGuestAccess }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                if let details = viewModel.details {
                    encryptionSection(details)
                    visibilitySection(details)
                    joinRuleSection(details)
                    historySection(details)
                    guestAccessSection(details)
                    if let callSetting = viewModel.callSetting {
                        callsSection(callSetting)
                    }
                } else if viewModel.isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                } else {
                    ContentUnavailableView {
                        Label("Couldn't Load Room", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(viewModel.loadError ?? "Room details are unavailable.")
                    } actions: {
                        Button("Retry") {
                            Task { await viewModel.retryLoading() }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding(.vertical)
            .disabled(isSaving)
        }
    }

    // MARK: - Calls

    private func callsSection(_ setting: CallSetting) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if setting.canChange {
                    Toggle(isOn: Binding(
                        get: { setting.isEnabled },
                        set: { enabled in
                            if enabled {
                                performUpdate { try await viewModel.setCallsEnabled(true) }
                            } else {
                                // Turning calls off ends any call in progress.
                                isConfirmingCallsOff = true
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Allow Calls")
                                .font(.callout)
                            Text(setting.isEnabled
                                 ? "Members can start and join calls in this room."
                                 : "Calls are turned off in this room.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 2)
                } else {
                    SecurityStatusRow(
                        icon: setting.isEnabled ? "phone.fill" : "phone.down",
                        color: setting.isEnabled ? .green : .secondary,
                        title: setting.isEnabled
                            ? String(localized: "Calls Allowed")
                            : String(localized: "Calls Off"),
                        detail: setting.isEnabled
                            ? String(localized: "Members can start and join calls in this room.")
                            : String(localized: "Calls are turned off in this room. A room admin can turn them on.")
                    )
                    .padding(.vertical, 2)
                }
                if !setting.homeserverSupportsCalls {
                    CallsUnsupportedNote()
                }
            }
        } label: {
            Label("Calls", systemImage: "phone")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .confirmationDialog("Turn Off Calls?", isPresented: $isConfirmingCallsOff) {
            Button("Turn Off Calls", role: .destructive) {
                performUpdate { try await viewModel.setCallsEnabled(false) }
            }
        } message: {
            Text("Calls in progress in this room will end.")
        }
    }

    // MARK: - Guest Access

    private func guestAccessSection(_ details: RoomDetails) -> some View {
        GroupBox {
            if canEditGuestAccess {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Guest Access", selection: Binding(
                        get: { details.guestAccess ?? "forbidden" },
                        set: { newValue in
                            performUpdate { try await viewModel.updateGuestAccess(newValue) }
                        }
                    )) {
                        Label("Guests Cannot Join", systemImage: "person.slash").tag("forbidden")
                        Label("Guests Can Join", systemImage: "person.badge.plus").tag("can_join")
                    }
                    .labelsHidden()
                    .pickerStyle(.radioGroup)

                    Text(RoomAccessLabels.guestAccessDescription(details.guestAccess))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 24)

                    Text("This setting requires guest account support on the homeserver.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 24)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            } else {
                SecurityStatusRow(
                    icon: RoomAccessLabels.guestAccessIcon(details.guestAccess),
                    color: .secondary,
                    title: RoomAccessLabels.guestAccessLabel(details.guestAccess),
                    detail: RoomAccessLabels.guestAccessDescription(details.guestAccess)
                )
                .padding(.vertical, 2)
            }
        } label: {
            Label("Guest Access", systemImage: "person.slash")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
    }

    // MARK: - Encryption

    private func encryptionSection(_ details: RoomDetails) -> some View {
        GroupBox {
            SecurityStatusRow(
                icon: details.isEncrypted ? "lock.fill" : "lock.open",
                color: details.isEncrypted ? .green : .orange,
                title: details.isEncrypted ? "End-to-End Encrypted" : "Not Encrypted",
                detail: details.isEncrypted
                    ? "Messages are secured with end-to-end encryption."
                    : "Messages are not encrypted and may be visible to the server."
            )
            .padding(.vertical, 2)
        } label: {
            Label("Encryption", systemImage: "lock.shield")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
    }

    // MARK: - Directory Visibility

    private func visibilitySection(_ details: RoomDetails) -> some View {
        GroupBox {
            if canEditVisibility {
                Toggle(isOn: Binding(
                    get: { details.isPublic },
                    set: { newValue in
                        performUpdate { try await viewModel.updateRoomVisibility(isPublic: newValue) }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Listed in Room Directory")
                            .font(.callout)
                        Text(details.isPublic
                             ? "This room appears in the public directory."
                             : "This room is hidden from the public directory.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 2)
            } else {
                SecurityStatusRow(
                    icon: details.isPublic ? "globe" : "eye.slash",
                    color: details.isPublic ? .blue : .secondary,
                    title: details.isPublic ? "Public Directory" : "Private",
                    detail: details.isPublic
                        ? "This room appears in the public directory."
                        : "This room is hidden from the public directory."
                )
                .padding(.vertical, 2)
            }
        } label: {
            Label("Directory Visibility", systemImage: "globe")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
    }

    // MARK: - Join Rule

    private func joinRuleSection(_ details: RoomDetails) -> some View {
        GroupBox {
            if canEditJoinRules {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Join Rule", selection: Binding(
                        get: { details.joinRule ?? "invite" },
                        set: { newValue in
                            performUpdate { try await viewModel.updateJoinRule(newValue) }
                        }
                    )) {
                        Label("Anyone Can Join", systemImage: "globe").tag("public")
                        Label("Invite Only", systemImage: "envelope").tag("invite")
                        Label("Request to Join", systemImage: "hand.raised").tag("knock")
                    }
                    .labelsHidden()
                    .pickerStyle(.radioGroup)

                    Text(RoomAccessLabels.joinRuleDescription(details.joinRule))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 24)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            } else {
                SecurityStatusRow(
                    icon: RoomAccessLabels.joinRuleIcon(details.joinRule),
                    color: .secondary,
                    title: RoomAccessLabels.joinRuleLabel(details.joinRule),
                    detail: RoomAccessLabels.joinRuleDescription(details.joinRule)
                )
                .padding(.vertical, 2)
            }
        } label: {
            Label("Who Can Join", systemImage: "door.left.hand.open")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
    }

    // MARK: - History Visibility

    private func historySection(_ details: RoomDetails) -> some View {
        GroupBox {
            if canEditHistoryVisibility {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("History Visibility", selection: Binding(
                        get: { details.historyVisibility ?? "shared" },
                        set: { newValue in
                            performUpdate { try await viewModel.updateHistoryVisibility(newValue) }
                        }
                    )) {
                        Label("Since Joined", systemImage: "person.badge.key").tag("joined")
                        Label("Since Invited", systemImage: "envelope").tag("invited")
                        Label("Full History", systemImage: "person.2").tag("shared")
                        Label("Anyone (World Readable)", systemImage: "globe").tag("world_readable")
                    }
                    .labelsHidden()
                    .pickerStyle(.radioGroup)

                    Text(RoomAccessLabels.historyDescription(details.historyVisibility))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 24)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            } else {
                SecurityStatusRow(
                    icon: RoomAccessLabels.historyIcon(details.historyVisibility),
                    color: RoomAccessLabels.historyColor(details.historyVisibility),
                    title: RoomAccessLabels.historyLabel(details.historyVisibility),
                    detail: RoomAccessLabels.historyDescription(details.historyVisibility)
                )
                .padding(.vertical, 2)
            }
        } label: {
            Label("Who Can Read History", systemImage: "clock.arrow.circlepath")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
    }

    // MARK: - Actions

    private func performUpdate(_ action: @escaping () async throws -> Void) {
        isSaving = true
        Task {
            defer { isSaving = false }
            try? await action()
        }
    }

}

// MARK: - Security Status Row

/// A read-only row displaying a status icon, title, and detail description.
/// Used in the Security and Settings inspector tabs to show non-editable state.
/// A note in a room's Calls settings when the user's homeserver can't make
/// calls: the settings still apply to members on other homeservers.
struct CallsUnsupportedNote: View {
    var body: some View {
        Text("Your homeserver doesn’t support calls, so you can’t join them. This room’s call settings still apply to members on other homeservers.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct SecurityStatusRow: View {
    let icon: String
    let color: Color
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(color)
                .frame(width: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
    }
}

#Preview("Read Only") {
    InspectorSecurityTab(viewModel: .preview())
        .environment(PreviewFixtures.previewClient())
        .frame(width: 280, height: 600)
}
#Preview("Admin") {
    InspectorSecurityTab(viewModel: .preview(asAdmin: true))
        .environment(PreviewFixtures.previewClient())
        .frame(width: 280, height: 600)
}

#Preview("Homeserver Without Calls") {
    let viewModel = TimelineInspectorViewModel.preview(asAdmin: true)
    viewModel.callSetting?.homeserverSupportsCalls = false
    return InspectorSecurityTab(viewModel: viewModel)
        .environment(PreviewFixtures.previewClient())
        .frame(width: 280, height: 1000)
}
