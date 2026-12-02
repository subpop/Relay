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

/// A sheet that presents the user's joined rooms for adding to a space.
///
/// The user can search and select rooms, then confirm to add them as children
/// of the current space via `m.space.child` state events.
struct AddRoomToSpaceSheet: View {
    @Environment(RelayClient.self) private var client
    @Environment(\.errorReporter) private var errorReporter
    @Environment(\.dismiss) private var dismiss

    let spaceId: String
    let spaceName: String
    var onAdded: () -> Void = {}

    /// Room IDs already in this space, excluded from the picker.
    let existingChildIds: Set<String>

    @State private var searchText = ""
    @State private var isAdding = false
    @State private var selectedRoomIds = Set<String>()
    @State private var addedRoomIds = Set<String>()

    /// The rooms available for adding — joined rooms not already in the space.
    private var availableRooms: [RelayRoom] {
        client.rooms.filter { room in
            room.membership == .join
                && !room.isSpace
                && !existingChildIds.contains(room.roomId.value)
                && !addedRoomIds.contains(room.roomId.value)
        }
    }

    /// Filtered rooms based on search text.
    private var filteredRooms: [RelayRoom] {
        guard !searchText.isEmpty else { return availableRooms }
        return availableRooms.filter { room in
            room.displayName.localizedStandardContains(searchText)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            Divider()

            if availableRooms.isEmpty {
                ContentUnavailableView(
                    "No Rooms Available",
                    systemImage: "tray",
                    description: Text("You have no joined rooms available to add.")
                )
                .frame(maxHeight: .infinity)
            } else {
                roomList
            }

            Divider()

            footer
        }
        .frame(width: 400, height: 480)
    }

    private var header: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Add Room to \(spaceName)")
                    .font(.headline)

                Spacer()
            }

            TextField("Search rooms\u{2026}", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
        }
        .padding()
    }

    private var roomList: some View {
        Form {
            Section {
                ForEach(filteredRooms, id: \.roomId) { room in
                    RoomPickerRow(
                        room: room,
                        isAdding: isAdding,
                        isSelected: selectedRoomIds.contains(room.roomId.value),
                        onToggle: { isSelected in
                            if isSelected {
                                selectedRoomIds.insert(room.roomId.value)
                            } else {
                                selectedRoomIds.remove(room.roomId.value)
                            }
                        }
                    )
                }
            }
        }
        .formStyle(.grouped)
    }

    private var footer: some View {
        HStack {
            Button("Cancel", role: .cancel) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .disabled(isAdding)

            Spacer()

            Button {
                addSelectedRooms()
            } label: {
                HStack(spacing: 6) {
                    if isAdding {
                        ProgressView()
                            .controlSize(.small)
                        Text("Adding\u{2026}")
                    } else {
                        Text("Add Selected")
                    }
                }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(isAdding || selectedRoomIds.isEmpty)
        }
        .padding()
    }

    private func addSelectedRooms() {
        guard !isAdding else { return }
        isAdding = true
        let selectedRooms = availableRooms.filter {
            selectedRoomIds.contains($0.roomId.value)
        }
        Task {
            var didAddRoom = false
            for room in selectedRooms {
                do {
                    try await client.addChildToSpace(childId: room.roomId.value, spaceId: spaceId)
                    addedRoomIds.insert(room.roomId.value)
                    selectedRoomIds.remove(room.roomId.value)
                    didAddRoom = true
                } catch {
                    errorReporter.report(.roomJoinFailed(error.localizedDescription))
                    if didAddRoom {
                        onAdded()
                    }
                    isAdding = false
                    return
                }
            }
            onAdded()
            dismiss()
        }
    }
}

// MARK: - Room Picker Row

/// A single selectable row in the room picker list.
private struct RoomPickerRow: View {
    let room: RelayRoom
    let isAdding: Bool
    let isSelected: Bool
    var onToggle: (Bool) -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button {
                onToggle(!isSelected)
            } label: {
                HStack(spacing: 12) {
                    AvatarView(
                        name: room.displayName,
                        mxcURL: room.avatarURL?.value,
                        size: 32)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(room.displayName)
                            .lineLimit(1)

                        if let topic = room.topic, !topic.isEmpty {
                            Text(topic)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 0)
                }
                .padding(.trailing, 12)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(isAdding)
            .accessibilityHidden(true)

            Toggle(isOn: Binding(
                get: { isSelected },
                set: { onToggle($0) }
            )) {
                EmptyView()
            }
            .labelsHidden()
            .toggleStyle(.checkbox)
            .accessibilityLabel(room.displayName)
            .disabled(isAdding)
        }
    }
}

// MARK: - Previews

#Preview {
    AddRoomToSpaceSheet(
        spaceId: "!space-work:matrix.org",
        spaceName: "Work",
        existingChildIds: ["!design:matrix.org"]
    )
    .environment(PreviewFixtures.previewClient())
}
