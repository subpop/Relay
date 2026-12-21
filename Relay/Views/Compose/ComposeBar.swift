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

/// The message composition bar at the bottom of the timeline.
///
/// ``ComposeBar`` presents the text field with inline mention pills,
/// attachment staging, reply/edit banners, and the attachment menu.
/// All compose state lives in a ``ComposeViewModel`` passed via `@Bindable`.
struct ComposeBar: View {
    @Bindable var compose: ComposeViewModel

    /// Called when the user submits a message.
    var onSend: () async -> Void

    /// Called when the user stages files (from file picker, drag, or paste).
    var onAttach: ([URL]) -> Void

    /// Called when the user selects a GIF from the picker.
    var onGIFSelected: (GIFSearchResult) async -> Void

    /// Room whose sticker packs the sticker picker offers.
    var roomId: RoomId

    /// Called when the user selects a sticker (the pack image and its shortcode).
    var onStickerSelected: (ImagePackImage, String) -> Void

    /// Called with a validated poll (question, options, max selections, kind).
    var onPollCreated: (String, [String], Int, PollKind) async -> Void

    @Environment(\.errorReporter) private var errorReporter
    @State private var pasteHandler = PasteHandler()
    @State private var mentionSuggestionsHeight: CGFloat = 0

    var body: some View {
        GlassEffectContainer(spacing: 4) {
            HStack(alignment: .bottom, spacing: 8) {
                actionButtons
                composeContent
            }
        }
        .animation(
            .easeOut(duration: 0.15),
            value: compose.mentionQuery != nil || compose.roomMentionQuery != nil
        )
        .animation(.spring(duration: 0.35, bounce: 0.15), value: compose.replyingTo != nil)
        .animation(.spring(duration: 0.35, bounce: 0.15), value: compose.editingMessage != nil)
        .fileImporter(
            isPresented: $compose.isShowingFilePicker,
            allowedContentTypes: ComposeViewModel.supportedFileTypes,
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result, !urls.isEmpty {
                onAttach(urls)
            }
        }
        .fileImporter(
            isPresented: $compose.isShowingImagePicker,
            allowedContentTypes: ComposeViewModel.supportedImageTypes,
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result, !urls.isEmpty {
                onAttach(urls)
            }
        }
        .sheet(isPresented: $compose.isShowingPollComposer) {
            PollComposerView {
                compose.isShowingPollComposer = false
            } onCreate: { question, options, maxSelections, kind in
                compose.isShowingPollComposer = false
                Task { await onPollCreated(question, options, maxSelections, kind) }
            }
        }
        .onDrop(
            of: ComposeViewModel.dropTypes,
            isTargeted: Binding(
                get: { compose.isDropTargeted },
                set: { targeted in
                    withAnimation(.easeOut(duration: 0.15)) {
                        compose.isDropTargeted = targeted
                    }
                }
            )
        ) { providers in
            guard !providers.isEmpty else { return false }
            compose.handleDropProviders(providers, errorReporter: errorReporter)
            return true
        }
        .onAppear { pasteHandler.startMonitoring() }
        .onDisappear { pasteHandler.stopMonitoring() }
        .onChange(of: pasteHandler.pastedURLs) { _, urls in
            guard let urls else { return }
            pasteHandler.pastedURLs = nil
            onAttach(urls)
        }
        .onChange(of: compose.mentionQuery) {
            compose.mentionSelectedIndex = 0
        }
        .onChange(of: compose.roomMentionQuery) {
            compose.mentionSelectedIndex = 0
        }
    }

    // MARK: - Compose Content

    private var composeContent: some View {
        ComposeBarContent(
            compose: compose,
            mentionSuggestionsHeight: $mentionSuggestionsHeight,
            roomId: roomId.value,
            onSend: onSend
        )
    }

    // MARK: - Action Buttons

    private var actionButtons: some View {
        ComposeBarActions(
            compose: compose, roomId: roomId, onGIFSelected: onGIFSelected,
            onStickerSelected: onStickerSelected)
    }
}

/// The main content area of the compose bar (text field, banners, attachments, mention suggestions).
private struct ComposeBarContent: View {
    @Bindable var compose: ComposeViewModel
    @Binding var mentionSuggestionsHeight: CGFloat
    let roomId: String
    @Environment(RelayClient.self) private var client
    @Environment(AppActions.self) private var appActions
    @State private var textViewHeight: CGFloat = MessageTextScale.baseFontSize * 1.2 + 16
    @State private var pendingMode: ComposeMode?
    @State private var isShowingLinkPrompt = false
    @State private var linkAddress = ""
    var onSend: () async -> Void

    var body: some View {
        VStack(spacing: 8) {
            if compose.mode == .richText {
                ComposeFormattingBar(activeFormats: compose.activeFormats) { format in
                    if format == .link {
                        linkAddress = ""
                        isShowingLinkPrompt = true
                    } else {
                        compose.formatSelectionHandler?(format, nil)
                    }
                }
                .glassEffect(in: .capsule)
            }

            VStack(alignment: .leading, spacing: 0) {
                if !compose.attachments.isEmpty {
                    AttachmentStagingView(compose: compose)
                }

                if compose.editingMessage != nil {
                    ReplyEditBanner(
                        label: "Editing Message",
                        systemImage: "pencil"
                    ) {
                        withAnimation(.spring(duration: 0.35, bounce: 0.15)) {
                            compose.cancelEdit()
                        }
                    }
                }

                HStack(alignment: .center, spacing: 0) {
                    ComposeModeMenu(mode: compose.mode) { mode in
                        guard mode != compose.mode else { return }
                        if compose.hasContent {
                            pendingMode = mode
                        } else {
                            compose.chooseMode(mode, for: roomId)
                        }
                    }
                    .padding(.leading, 8)

                    ComposeTextView(
                        text: $compose.text,
                        richText: $compose.richText,
                        activeFormats: $compose.activeFormats,
                        mode: compose.mode,
                        snapshotRichTextHandler: $compose.snapshotRichTextHandler,
                        formatSelectionHandler: $compose.formatSelectionHandler,
                        mentionQuery: $compose.mentionQuery,
                        roomMentionQuery: $compose.roomMentionQuery,
                        insertMentionHandler: $compose.insertMentionHandler,
                        insertRoomMentionHandler: $compose.insertRoomMentionHandler,
                        showEmojiPaletteHandler: $compose.showEmojiPaletteHandler,
                        onSubmit: {
                            if compose.hasContent {
                                Task { await onSend() }
                            }
                        },
                        onCancel: compose.editingMessage != nil || compose.replyingTo != nil ? {
                            withAnimation(.spring(duration: 0.35, bounce: 0.15)) {
                                if compose.editingMessage != nil {
                                    compose.cancelEdit()
                                } else {
                                    compose.cancelReply()
                                }
                            }
                        } : nil,
                        onHeightChange: { textViewHeight = $0 },
                        onMentionNavigateUp: {
                            compose.mentionSelectedIndex = max(
                                0, compose.mentionSelectedIndex - 1
                            )
                        },
                        onMentionNavigateDown: {
                            compose.mentionSelectedIndex += 1
                        },
                        onMentionConfirm: {
                            if compose.roomMentionQuery != nil {
                                return compose.confirmSelectedRoom(from: client.rooms)
                            }
                            return compose.confirmSelectedMention()
                        },
                        shouldFocus: $compose.shouldFocusTextField,
                        appActions: appActions,
                        onLink: {
                            linkAddress = ""
                            isShowingLinkPrompt = true
                        }
                    )
                    .frame(height: textViewHeight)
                    .overlay(alignment: .topLeading) {
                        if compose.text.isEmpty {
                            // Placeholder positioned to match textContainerInset (8, 8)
                            // plus lineFragmentPadding (4).
                            Text("Message")
                                .foregroundStyle(.placeholder)
                                .padding(.leading, 12)
                                .padding(.top, 8)
                                .allowsHitTesting(false)
                        }
                    }
                    ComposeSendButton(
                        isVisible: compose.hasContent,
                        isReplying: compose.replyingTo != nil
                    ) {
                        Task { await onSend() }
                    }
                }
            }
            .glassEffect(
                in: .rect(cornerRadius: !compose.attachments.isEmpty ? 16 : 20)
            )
            .overlay(
                RoundedRectangle(
                    cornerRadius: !compose.attachments.isEmpty ? 18 : 22,
                    style: .continuous
                )
                .strokeBorder(Color.accentColor, lineWidth: 2)
                .padding(-4)
                .opacity(compose.isDropTargeted ? 1 : 0)
            )
            .overlay(alignment: .topLeading) {
                if compose.roomMentionQuery != nil {
                    RoomMentionSuggestionView(compose: compose, rooms: client.rooms) { room in
                        compose.selectRoom(room)
                    }
                    .padding(.horizontal, 4)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        mentionSuggestionsHeight = height
                    }
                    .offset(y: -(mentionSuggestionsHeight + 4))
                } else if compose.mentionQuery != nil {
                    MentionSuggestionView(compose: compose) { member in
                        compose.selectMention(member)
                    }
                    .padding(.horizontal, 4)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        mentionSuggestionsHeight = height
                    }
                    .offset(y: -(mentionSuggestionsHeight + 4))
                }
            }
        }
        .modifier(ComposePrompts(
            compose: compose, roomId: roomId, pendingMode: $pendingMode,
            isShowingLinkPrompt: $isShowingLinkPrompt, linkAddress: $linkAddress))
    }
}

private struct ComposePrompts: ViewModifier {
    let compose: ComposeViewModel
    let roomId: String
    @Binding var pendingMode: ComposeMode?
    @Binding var isShowingLinkPrompt: Bool
    @Binding var linkAddress: String

    private var linkURL: URL? {
        guard let url = URL(string: linkAddress),
              ["https", "http"].contains(url.scheme?.lowercased() ?? "")
        else { return nil }
        return url
    }

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "Convert Draft?",
                isPresented: Binding(
                    get: { pendingMode != nil },
                    set: { if !$0 { pendingMode = nil } }
                )
            ) {
                if let pendingMode {
                    Button("Convert to \(pendingMode.label)") {
                        compose.chooseMode(pendingMode, for: roomId)
                        self.pendingMode = nil
                    }
                }
                Button("Cancel", role: .cancel) { pendingMode = nil }
            } message: {
                Text("Switching modes converts the current draft. Formatting unsupported by the new mode may be removed.")
            }
            .alert("Add Link", isPresented: $isShowingLinkPrompt) {
                TextField("https://example.com", text: $linkAddress)
                Button("Add Link") {
                    compose.formatSelectionHandler?(.link, linkURL)
                }
                .disabled(linkURL == nil)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Select the text to link before choosing Add Link.")
            }
    }
}

private struct ComposeModeMenu: View {
    let mode: ComposeMode
    let onModeChange: (ComposeMode) -> Void

    var body: some View {
        Menu {
            ForEach(ComposeMode.allCases) { option in
                Toggle(option.label, isOn: Binding(
                    get: { mode == option },
                    set: { if $0 { onModeChange(option) } }
                ))
            }
        } label: {
            Image(systemName: "textformat")
        }
        .accessibilityLabel("Compose mode: \(mode.label)")
        .help("Compose mode: \(mode.label)")
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

private struct ComposeFormattingBar: View {
    let activeFormats: Set<ComposeFormat>
    let onFormat: (ComposeFormat) -> Void

    var body: some View {
        HStack {
            ComposeFormatButton("Bold", systemImage: "bold", isActive: activeFormats.contains(.bold)) { onFormat(.bold) }
            ComposeFormatButton("Italic", systemImage: "italic", isActive: activeFormats.contains(.italic)) { onFormat(.italic) }
            ComposeFormatButton("Underline", systemImage: "underline", isActive: activeFormats.contains(.underline)) { onFormat(.underline) }
            ComposeFormatButton("Strikethrough", systemImage: "strikethrough", isActive: activeFormats.contains(.strikethrough)) { onFormat(.strikethrough) }
            ComposeFormatButton("Link", systemImage: "link", isActive: activeFormats.contains(.link)) { onFormat(.link) }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }
}

private struct ComposeFormatButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    let isActive: Bool
    let action: () -> Void

    init(_ title: LocalizedStringKey, systemImage: String, isActive: Bool, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.isActive = isActive
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .frame(width: 16, height: 16)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(isActive ? Color.accentColor : .primary)
    }
}

/// The send button at the trailing end of the compose field.
///
/// It takes up its space even while hidden, so the text doesn't reflow when
/// the first character is typed.
private struct ComposeSendButton: View {
    var isVisible: Bool
    var isReplying: Bool
    var action: () -> Void

    var body: some View {
        Button("Send", systemImage: isReplying ? "arrow.turn.up.left" : "arrow.up", action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.circle)
            .opacity(isVisible ? 1 : 0)
            .scaleEffect(isVisible ? 1 : 0.6)
            .animation(.spring(duration: 0.25, bounce: 0.2), value: isVisible)
            .disabled(!isVisible)
            .accessibilityHidden(!isVisible)
            .padding(.trailing, 8)
    }
}

/// The plus button on the left side of the compose bar, and the popovers it opens:
/// the attachment menu, then the GIF and sticker pickers it leads to.
private struct ComposeBarActions: View {
    @Bindable var compose: ComposeViewModel
    var roomId: RoomId
    var onGIFSelected: (GIFSearchResult) async -> Void
    var onStickerSelected: (ImagePackImage, String) -> Void

    var body: some View {
        Button {
            compose.isShowingAttachmentMenu = true
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 15, weight: .regular))
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Attachments")
        .glassEffect(in: .circle)
        .popover(isPresented: $compose.isShowingAttachmentMenu, arrowEdge: .top) {
            AttachmentMenuView(compose: compose) {
                compose.showEmojiPalette()
            }
        }
        .popover(isPresented: $compose.isShowingGIFPicker, arrowEdge: .top) {
            GIFPickerView { gif in
                compose.isShowingGIFPicker = false
                Task { await onGIFSelected(gif) }
            }
        }
        .popover(isPresented: $compose.isShowingStickerPicker, arrowEdge: .top) {
            StickerPickerView(roomId: roomId) { image, shortcode in
                compose.isShowingStickerPicker = false
                onStickerSelected(image, shortcode)
            }
        }
    }
}

/// The attachment options shown in the compose bar's plus-button popover.
///
/// A custom popover (rather than a `Menu`) so each option renders an
/// explicit icon alongside its label.
private struct AttachmentMenuView: View {
    @Bindable var compose: ComposeViewModel
    var onShowEmojiPalette: () -> Void

    @State private var shouldShowEmojiPalette = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            AttachmentMenuRow(title: "Files", systemImage: "folder") {
                compose.isShowingAttachmentMenu = false
                compose.isShowingFilePicker = true
            }
            AttachmentMenuRow(title: "Images", systemImage: "photo") {
                compose.isShowingAttachmentMenu = false
                compose.isShowingImagePicker = true
            }
            AttachmentMenuRow(title: "GIFs", systemImage: "number") {
                compose.isShowingAttachmentMenu = false
                compose.isShowingGIFPicker = true
            }
            AttachmentMenuRow(title: "Stickers", image: "custom.square.sticker") {
                compose.isShowingAttachmentMenu = false
                compose.isShowingStickerPicker = true
            }
            AttachmentMenuRow(title: "Emoji", systemImage: "face.smiling") {
                shouldShowEmojiPalette = true
                compose.isShowingAttachmentMenu = false
            }
            AttachmentMenuRow(title: "Poll", systemImage: "chart.bar") {
                compose.isShowingAttachmentMenu = false
                compose.isShowingPollComposer = true
            }
        }
        .padding(6)
        .frame(minWidth: 180)
        .onDisappear {
            // Let the popover release focus before opening Character Viewer.
            if shouldShowEmojiPalette {
                onShowEmojiPalette()
            }
        }
    }
}

/// One icon-plus-label row in the attachment options popover.
private struct AttachmentMenuRow: View {
    var title: LocalizedStringKey
    private var icon: Image
    var action: () -> Void

    @State private var isHovering = false

    /// A row with an SF Symbol.
    init(title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void) {
        self.init(title: title, icon: Image(systemName: systemImage), action: action)
    }

    /// A row with a custom symbol or image from the asset catalog.
    init(title: LocalizedStringKey, image: String, action: @escaping () -> Void) {
        self.init(title: title, icon: Image(image), action: action)
    }

    private init(title: LocalizedStringKey, icon: Image, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                icon
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                Text(title)
                Spacer(minLength: 16)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(.rect(cornerRadius: 6))
            .background(
                isHovering ? Color.primary.opacity(0.08) : .clear,
                in: .rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Previews

private let previewMembers: [RoomMemberDetails] = [
    RoomMemberDetails(
        userId: UserId(unchecked: "@alice:matrix.org"), displayName: "Alice Smith", role: .administrator
    ),
    RoomMemberDetails(
        userId: UserId(unchecked: "@bob:matrix.org"), displayName: "Bob Chen", role: .moderator
    ),
    RoomMemberDetails(userId: UserId(unchecked: "@charlie:matrix.org"), displayName: "Charlie Davis"),
    RoomMemberDetails(userId: UserId(unchecked: "@diana:matrix.org"), displayName: "Diana Evans"),
]

private let previewRoomId = RoomId(unchecked: "!preview:matrix.org")

#Preview("Empty") {
    ComposeBar(
        compose: {
            let vm = ComposeViewModel()
            vm.members = previewMembers
            return vm
        }(),
        onSend: {},
        onAttach: { _ in },
        onGIFSelected: { _ in },
        roomId: previewRoomId,
        onStickerSelected: { _, _ in },
        onPollCreated: { _, _, _, _ in }
    )
    .environment(AppActions())
    .frame(width: 400)
}

#Preview("With Text") {
    ComposeBar(
        compose: {
            let vm = ComposeViewModel()
            vm.text = "Hello, world!"
            vm.members = previewMembers
            return vm
        }(),
        onSend: {},
        onAttach: { _ in },
        onGIFSelected: { _ in },
        roomId: previewRoomId,
        onStickerSelected: { _, _ in },
        onPollCreated: { _, _, _, _ in }
    )
    .environment(AppActions())
    .frame(width: 400)
}

#Preview("With Attachments") {
    ComposeBar(
        compose: {
            let vm = ComposeViewModel()
            vm.text = "Check these out"
            vm.members = previewMembers
            vm.attachments = [
                StagedAttachment(
                    url: URL(fileURLWithPath: "/tmp/photo.jpg"),
                    filename: "photo.jpg",
                    thumbnail: nil
                ),
                StagedAttachment(
                    url: URL(fileURLWithPath: "/tmp/document.pdf"),
                    filename: "document.pdf",
                    thumbnail: nil,
                    caption: "Project brief"
                ),
            ]
            return vm
        }(),
        onSend: {},
        onAttach: { _ in },
        onGIFSelected: { _ in },
        roomId: previewRoomId,
        onStickerSelected: { _, _ in },
        onPollCreated: { _, _, _, _ in }
    )
    .environment(AppActions())
    .frame(width: 500)
}

#Preview("With Mention Suggestions") {
    VStack {
        Spacer()
        ComposeBar(
            compose: {
                let vm = ComposeViewModel()
                vm.text = "Hey @ali"
                vm.members = previewMembers
                vm.mentionQuery = "ali"
                return vm
            }(),
            onSend: {},
            onAttach: { _ in },
            onGIFSelected: { _ in },
            roomId: previewRoomId,
            onStickerSelected: { _, _ in },
            onPollCreated: { _, _, _, _ in }
        )
        .environment(PreviewFixtures.previewClient())
        .environment(AppActions())
        .frame(width: 400)
    }
    .frame(height: 350)
}
