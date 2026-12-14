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

import SwiftUI

/// A sheet for inviting a user to a room or space by their Matrix user ID.
struct InviteUserSheet: View {
    @Environment(RelayClient.self) private var client
    @Environment(\.dismiss) private var dismiss
    @Environment(\.errorReporter) private var errorReporter

    let roomId: String
    let destinationName: String

    @State private var userId = ""
    @State private var isInviting = false
    @FocusState private var isFieldFocused: Bool

    private var trimmedUserId: String {
        userId.trimmingCharacters(in: .whitespaces)
    }

    private var isValidUserId: Bool {
        trimmedUserId.hasPrefix("@") && trimmedUserId.contains(":")
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            formContent
        }
        .frame(width: 420, height: 220)
        .onAppear { isFieldFocused = true }
    }

    private var header: some View {
        HStack {
            Button("Cancel") {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            Spacer()

            Text("Invite to \(destinationName)")
                .fontWeight(.semibold)
                .lineLimit(1)

            Spacer()

            Button {
                inviteUser()
            } label: {
                HStack {
                    if isInviting {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(isInviting ? "Inviting…" : "Invite")
                }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!isValidUserId || isInviting)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var formContent: some View {
        Form {
            Section {
                TextField("Matrix User ID", text: $userId, prompt: Text("e.g. @alice:matrix.org"))
                    .focused($isFieldFocused)
                    .autocorrectionDisabled()
                    .onSubmit {
                        if isValidUserId && !isInviting {
                            inviteUser()
                        }
                    }
            } footer: {
                Text("Enter a full Matrix user ID including the server (e.g. @alice:matrix.org).")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func inviteUser() {
        let userId = trimmedUserId
        guard isValidUserId, !isInviting else { return }
        isInviting = true

        Task {
            do {
                try await client.inviteUser(roomId: roomId, userId: userId)
                dismiss()
            } catch {
                errorReporter.report(.roomJoinFailed(error.localizedDescription))
                isInviting = false
            }
        }
    }
}

#Preview("Invite User") {
    InviteUserSheet(
        roomId: "!space-work:matrix.org",
        destinationName: "Work"
    )
    .environment(PreviewFixtures.previewClient())
}
