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
import MatrixKit
import OSLog
import UniformTypeIdentifiers

private nonisolated let composeSignposter = OSSignposter(
    subsystem: "app.subpop.Relay.performance", category: "MessageSend")

/// Owns all state and logic for the message compose bar.
///
/// ``ComposeViewModel`` consolidates draft text, reply/edit context,
/// staged attachments, and mention tracking into a single `@Observable`
/// object. Views bind to it via `@State` (owner) or `@Bindable` (children).
@Observable
final class ComposeViewModel {

    // MARK: - Draft State

    /// The current draft message text (plain text with user IDs for pills).
    var text = ""

    /// The input syntax of this draft. Room defaults are applied when it is created.
    var mode: ComposeMode = .richText
    var defaultMode: ComposeMode = .richText

    /// Formatting shared by every character in the selection, or active for typing at the caret.
    var activeFormats: Set<ComposeFormat> = []

    /// Editor snapshot for rich-text sends; attachment attributes retain mention links.
    @ObservationIgnored var richText: NSAttributedString?

    /// Bridge for converting the active editor before a mode change or send.
    @ObservationIgnored var snapshotRichTextHandler: (() -> NSAttributedString?)?

    /// Applies a formatting action to the editor's selection.
    @ObservationIgnored var formatSelectionHandler: ((_ format: ComposeFormat, _ url: URL?) -> Void)?

    /// The message being replied to, if any.
    var replyingTo: ObservableTimelineEvent?

    /// Transient flag that requests the compose text field to become first
    /// responder. Automatically reset to `false` after focus is applied.
    var shouldFocusTextField = false

    /// The message being edited, if any.
    var editingMessage: ObservableTimelineEvent?

    /// Files staged for sending (shown as capsules in the compose bar).
    var attachments: [StagedAttachment] = []

    /// Resolved user mentions tracked alongside the draft.
    var mentions: [Mention] = []

    // MARK: - Mention Autocomplete

    /// The active `@`-query string, or `nil` when autocomplete is inactive.
    var mentionQuery: String?

    /// The active `#`-query string, or `nil` when room autocomplete is inactive.
    var roomMentionQuery: String?

    /// The highlighted row index in the mention suggestion list.
    var mentionSelectedIndex = 0

    /// Room members available for `@` mention autocomplete.
    var members: [RoomMemberDetails] = []

    /// Room links tracked alongside the draft.
    var roomMentions: [RoomMention] = []

    // MARK: - UI State

    /// Whether the file picker sheet is presented.
    var isShowingFilePicker = false

    /// Whether the photo/image picker sheet is presented.
    var isShowingImagePicker = false

    /// Whether the GIF picker popover is presented.
    var isShowingGIFPicker = false

    /// Whether the sticker picker popover is presented.
    var isShowingStickerPicker = false

    /// Whether the poll composer sheet is presented.
    var isShowingPollComposer = false

    /// Whether the attachment options popover is presented.
    var isShowingAttachmentMenu = false

    /// Whether a drag operation is currently hovering over the compose bar.
    var isDropTargeted = false

    /// The ID of the attachment whose caption field is being edited inline.
    var editingCaptionId: UUID?

    // MARK: - Size Limits

    /// The largest message body Relay sends as an event, in bytes. Matrix
    /// caps events at 64 KiB; this leaves room for the event envelope and
    /// encryption overhead.
    static let maxEventContentSize = 40_000

    /// The server's upload limit in bytes, or `nil` when unknown or unlimited.
    var maxUploadSize: Int?

    /// Whether the draft text is too long to send as a message.
    var isShowingOversizedTextAlert = false

    /// The staged attachment that exceeds the server's upload limit, while
    /// its alert is presented.
    var oversizedAttachment: StagedAttachment?

    /// The ID of the attachment being uploaded to iCloud for a link.
    var publishingAttachmentId: UUID?

    @ObservationIgnored
    private var linkTask: Task<Void, Never>?

    // MARK: - Text View Bridge

    /// Closure set by ``ComposeTextView`` to insert a mention pill into the text view.
    /// Called by ``selectMention(_:)`` to bridge from the view model to the
    /// `ComposeTextView.Coordinator`.
    ///
    /// Excluded from observation because this is a callback bridge, not
    /// display state. Writing it must not invalidate the view graph.
    @ObservationIgnored
    var insertMentionHandler: ((_ userId: String, _ displayName: String) -> Void)?

    /// Closure set by ``ComposeTextView`` to insert a room capsule into the text view.
    @ObservationIgnored
    var insertRoomMentionHandler: ((_ roomId: String, _ displayName: String) -> Void)?

    /// Called by ``showEmojiPalette()`` to bridge from the view model to the
    /// `ComposeTextView.Coordinator`. Excluded from observation for the same
    /// reason as ``insertMentionHandler``.
    @ObservationIgnored
    var showEmojiPaletteHandler: (() -> Void)?

    // MARK: - Supported Types

    /// UTTypes accepted by the file picker and drop target.
    static let supportedTypes: [UTType] = [.image, .movie, .audio, .item]

    /// UTTypes for the Files menu entry (any file).
    static let supportedFileTypes: [UTType] = [.item]

    /// UTTypes for the Images menu entry (photos and videos).
    static let supportedImageTypes: [UTType] = [.image, .movie]

    // MARK: - Computed Properties

    /// Whether the compose bar has any sendable content.
    var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    /// The filtered member list matching the current mention query.
    var filteredMentionMembers: [RoomMemberDetails] {
        let query = mentionQuery ?? ""
        if query.isEmpty {
            return Array(members.prefix(12))
        }

        let searchQuery = Self.mentionSearchKey(query)
        guard !searchQuery.isEmpty else { return [] }
        return members.filter { member in
            let name = Self.mentionSearchKey(member.resolvedName)
            let userId = Self.mentionSearchKey(member.userId.value)
            return name.localizedStandardContains(searchQuery)
                || userId.localizedStandardContains(searchQuery)
        }
    }

    /// The joined rooms matching the current room-link query.
    func filteredMentionRooms(from rooms: [RelayRoom]) -> [RelayRoom] {
        let query = roomMentionQuery ?? ""
        let joinedRooms = rooms.filter { $0.membership == .join }
        guard !query.isEmpty else { return Array(joinedRooms.prefix(12)) }

        let searchQuery = Self.mentionSearchKey(query)
        guard !searchQuery.isEmpty else { return [] }
        return joinedRooms.filter { room in
            let searchableValues = [room.displayName] + [
                room.name,
                room.canonicalAlias,
                room.roomId.value,
            ].compactMap { $0 } + room.altAliases
            return searchableValues.contains {
                Self.mentionSearchKey($0).localizedStandardContains(searchQuery)
            }
        }
    }

    /// Canonicalizes and folds user-entered text and member fields so
    /// canonically equivalent, diacritic-bearing, and Latin-script variants
    /// match predictably.
    private static func mentionSearchKey(_ string: String) -> String {
        let folded = string.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return folded.applyingTransform(StringTransform("Latin-ASCII"), reverse: false)
            ?? folded
    }

    // MARK: - Mention Actions

    /// Confirms the currently highlighted mention suggestion.
    ///
    /// Returns `true` if a suggestion was selected, or `false` when the
    /// suggestion list was empty (no match to confirm).  When returning
    /// `false`, `mentionQuery` is cleared so the caller can fall through
    /// to normal Return-to-send behaviour.
    @discardableResult
    func confirmSelectedMention() -> Bool {
        let matches = filteredMentionMembers
        guard !matches.isEmpty else {
            mentionQuery = nil
            return false
        }
        let index = max(0, min(mentionSelectedIndex, matches.count - 1))
        selectMention(matches[index])
        return true
    }

    /// Confirms the currently highlighted room suggestion.
    @discardableResult
    func confirmSelectedRoom(from rooms: [RelayRoom]) -> Bool {
        let matches = filteredMentionRooms(from: rooms)
        guard !matches.isEmpty else {
            roomMentionQuery = nil
            return false
        }
        let index = max(0, min(mentionSelectedIndex, matches.count - 1))
        selectRoom(matches[index])
        return true
    }

    /// Opens the system emoji picker for the text field. Does nothing until
    /// the text field exists.
    func showEmojiPalette() {
        showEmojiPaletteHandler?()
    }

    /// Inserts a mention pill for the given member via the text view coordinator.
    ///
    /// Calls the ``insertMentionHandler`` closure (set by ``ComposeBar``)
    /// which bridges into the `ComposeTextView.Coordinator.insertMention()` method.
    /// Also appends a ``Mention`` record for serialization at send time.
    func selectMention(_ member: RoomMemberDetails) {
        let displayName = member.resolvedName
        insertMentionHandler?(member.userId.value, displayName)
        mentions.append(Mention(userId: member.userId.value, displayName: displayName))
        mentionQuery = nil
        roomMentionQuery = nil
        mentionSelectedIndex = 0
    }

    /// Inserts a clickable room capsule and tracks it for Matrix.to serialization.
    func selectRoom(_ room: RelayRoom) {
        let displayName = room.displayName
        insertRoomMentionHandler?(room.roomId.value, displayName)
        roomMentions.append(RoomMention(roomId: room.roomId.value, displayName: displayName))
        roomMentionQuery = nil
        mentionQuery = nil
        mentionSelectedIndex = 0
    }

    // MARK: - Reply / Edit

    /// Cancels the current reply.
    func cancelReply() {
        replyingTo = nil
    }

    /// Cancels the current edit, restoring the draft to empty.
    func cancelEdit() {
        editingMessage = nil
        text = ""
        richText = nil
        mentions = []
        roomMentions = []
        restoreDefaultMode()
    }

    // MARK: - Send

    /// Sends the current draft (text + attachments), handling edit vs. new message.
    ///
    /// - Parameters:
    ///   - viewModel: The timeline view model to send through.
    ///   - client: The client, used to donate a share-sheet interaction after sending.
    ///   - sendTypingNotifications: Whether typing notices are enabled.
    ///   - onScrollToBottom: Called when a new message is sent (not an edit).
    func send(
        using viewModel: TimelineViewModel,
        client: RelayClient,
        sendTypingNotifications: Bool,
        onScrollToBottom: (() -> Void)? = nil
    ) {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = attachments
        guard !trimmedText.isEmpty || !pendingAttachments.isEmpty else { return }

        // Filter out stale mentions whose pills were deleted from the text
        // view, and deduplicate user IDs for the m.mentions event field.
        var content = messageContent()
        let mentionedUserIds = content.mentions?.userIds?.map(\.value) ?? []
        let messageText = content.body
        // `/me` is a command only in formatted modes; plain text is always literal.
        if mode != .plainText, editingMessage == nil, replyingTo == nil,
           messageText.hasPrefix("/me "), !messageText.dropFirst(4).allSatisfy(\.isWhitespace) {
            content.body = String(messageText.dropFirst(4))
            content.msgtype = .emote
            if mode == .markdown {
                content = .markdown(content.body, mentions: content.mentions, msgtype: .emote)
            } else if mode == .richText {
                let source = snapshotRichTextHandler?() ?? richText ?? NSAttributedString(string: text)
                let formatted = NSMutableAttributedString(attributedString: source)
                if formatted.string.hasPrefix("/me ") {
                    formatted.deleteCharacters(in: NSRange(location: 0, length: 4))
                    content.formattedBody = ComposeFormatting.html(from: formatted)
                }
            }
        }

        // Keep the draft intact and ask the user how to proceed.
        if Self.exceedsEventSizeLimit(content) {
            isShowingOversizedTextAlert = true
            return
        }
        if let oversized = pendingAttachments.first(where: isOversized) {
            oversizedAttachment = oversized
            return
        }

        if let editing = editingMessage {
            let editId = editing.eventId.value
            text = ""
            richText = nil
            mentions = []
            roomMentions = []
            editingMessage = nil
            restoreDefaultMode()
            Task {
                if sendTypingNotifications {
                    await viewModel.setTyping(false)
                }
                await viewModel.edit(
                    messageId: editId, content: content, mentionedUserIds: mentionedUserIds
                )
            }
            return
        }

        let replyEventId = replyingTo?.eventId.value
        let galleryCaption = Self.galleryCaption(
            text: messageText, attachmentCount: pendingAttachments.count,
            galleriesEnabled: UserDefaults.standard.bool(forKey: Self.galleriesLabsKey))
        text = ""
        richText = nil
        mentions = []
        roomMentions = []
        replyingTo = nil
        attachments = []
        restoreDefaultMode()
        onScrollToBottom?()
        Task {
            let sendState = composeSignposter.beginInterval(
                "composeSend", id: composeSignposter.makeSignpostID(),
                "attachments \(pendingAttachments.count)")
            defer { composeSignposter.endInterval("composeSend", sendState) }

            async let typingStop = stopTypingNotification(
                ifEnabled: sendTypingNotifications, using: viewModel)
            if let galleryCaption {
                await viewModel.sendGallery(
                    files: pendingAttachments.map { attachment in
                        let itemCaption = attachment.caption.trimmingCharacters(
                            in: .whitespacesAndNewlines)
                        return (attachment.url, attachment.filename,
                            itemCaption.isEmpty ? nil : itemCaption)
                    },
                    caption: galleryCaption,
                    formattedCaption: messageText.isEmpty ? nil : content.formattedBody,
                    inReplyTo: replyEventId, mentionedUserIds: mentionedUserIds)
            } else {
                if !messageText.isEmpty {
                    let messageState = composeSignposter.beginInterval(
                        "sendTextFromTimeline", id: composeSignposter.makeSignpostID())
                    await viewModel.send(
                        content: content, inReplyTo: replyEventId,
                        mentionedUserIds: mentionedUserIds
                    )
                    composeSignposter.endInterval("sendTextFromTimeline", messageState)
                }
                for attachment in pendingAttachments {
                    let caption = attachment.caption.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    await viewModel.sendAttachment(
                        url: attachment.url, caption: caption.isEmpty ? nil : caption,
                        inReplyTo: replyEventId
                    )
                }
            }
            await typingStop
            client.donateOutgoingInteraction(roomId: viewModel.roomId)
        }
    }

    // MARK: - Galleries

    /// `UserDefaults` key for the Labs option that sends several staged
    /// attachments as one gallery message (MSC4274).
    static let galleriesLabsKey = "labs.galleries"

    /// The caption for sending the draft as a gallery, or nil when it goes
    /// out as separate messages: galleries need the Labs option and two or
    /// more attachments. The typed text is the caption; without text, a
    /// summary stands in so clients without gallery support show something.
    static func galleryCaption(
        text: String, attachmentCount: Int, galleriesEnabled: Bool
    ) -> String? {
        guard galleriesEnabled, attachmentCount >= 2 else { return nil }
        return text.isEmpty ? GallerySummary.text(for: attachmentCount) : text
    }

    // MARK: - Oversized Content

    /// Whether `text`, once converted to a Matrix message, is too large to send.
    static func exceedsEventSizeLimit(_ text: String) -> Bool {
        exceedsEventSizeLimit(.markdown(text))
    }

    static func exceedsEventSizeLimit(_ content: MessageContent) -> Bool {
        guard let data = try? JSONEncoder().encode(content) else { return false }
        return data.count > maxEventContentSize
    }

    /// Whether the attachment is larger than the server accepts.
    func isOversized(_ attachment: StagedAttachment) -> Bool {
        guard let maxUploadSize else { return false }
        return attachment.fileSize > maxUploadSize
    }

    /// Replaces the draft text with a `Message.txt` attachment and sends.
    func sendTextAsFile(
        using viewModel: TimelineViewModel,
        client: RelayClient,
        sendTypingNotifications: Bool,
        errorReporter: ErrorReporter,
        onScrollToBottom: (() -> Void)? = nil
    ) {
        let messageText = messageContent().body
        let folder = FileManager.default.temporaryDirectory.appending(
            path: UUID().uuidString, directoryHint: .isDirectory)
        let fileURL = folder.appending(path: "Message.txt", directoryHint: .notDirectory)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try messageText.write(to: fileURL, atomically: true, encoding: .utf8)
        } catch {
            errorReporter.report(
                .fileCopyFailed(filename: "Message.txt", reason: error.localizedDescription))
            return
        }
        text = ""
        richText = nil
        mentions = []
        attachments.append(StagedAttachment(url: fileURL, filename: "Message.txt", thumbnail: nil))
        send(
            using: viewModel, client: client,
            sendTypingNotifications: sendTypingNotifications,
            onScrollToBottom: onScrollToBottom)
    }

    /// Uploads the attachment to iCloud Drive, then sends a link to it in
    /// place of the file along with the rest of the draft.
    func sendICloudLink(
        for attachment: StagedAttachment,
        using viewModel: TimelineViewModel,
        client: RelayClient,
        sendTypingNotifications: Bool,
        errorReporter: ErrorReporter,
        onScrollToBottom: (() -> Void)? = nil
    ) {
        guard publishingAttachmentId == nil else { return }
        publishingAttachmentId = attachment.id
        linkTask = Task {
            defer {
                publishingAttachmentId = nil
                linkTask = nil
            }
            do {
                let link = try await ICloudLinkPublisher.publishLink(
                    for: attachment.url, filename: attachment.filename)
                guard attachments.contains(where: { $0.id == attachment.id }) else { return }
                attachments.removeAll { $0.id == attachment.id }
                let size = Int64(attachment.fileSize).formatted(.byteCount(style: .file))
                if mode == .richText {
                    let updated = NSMutableAttributedString(attributedString: currentRichText())
                    if !text.isEmpty { updated.append(NSAttributedString(string: "\n")) }
                    updated.append(NSAttributedString(
                        string: attachment.filename, attributes: [.link: link]))
                    updated.append(NSAttributedString(string: " (\(size))"))
                    richText = updated
                    text = ComposeFormatting.draftText(from: updated)
                } else {
                    let line = mode == .markdown
                        ? "[\(attachment.filename)](\(link.absoluteString)) (\(size))"
                        : "\(attachment.filename) (\(size)): \(link.absoluteString)"
                    text = text.isEmpty ? line : text + "\n" + line
                }
                send(
                    using: viewModel, client: client,
                    sendTypingNotifications: sendTypingNotifications,
                    onScrollToBottom: onScrollToBottom)
            } catch is CancellationError {
                return
            } catch {
                RelayLog.messaging.error("iCloud link failed filename=\(attachment.filename, privacy: .private) error=\(error, privacy: .private)")
                errorReporter.report(
                    .iCloudLinkFailed(
                        filename: attachment.filename, reason: error.localizedDescription))
            }
        }
    }

    /// Cancels an in-progress iCloud upload.
    func cancelICloudLink() {
        linkTask?.cancel()
    }

    private func stopTypingNotification(
        ifEnabled enabled: Bool, using viewModel: TimelineViewModel
    ) async {
        guard enabled else { return }
        let state = composeSignposter.beginInterval(
            "stopTypingNotification", id: composeSignposter.makeSignpostID())
        defer { composeSignposter.endInterval("stopTypingNotification", state) }
        await viewModel.setTyping(false)
    }

    // MARK: - Attachments

    /// Stages selected files as ``StagedAttachment`` capsules in the compose bar.
    ///
    /// Files are copied to a temp directory so security-scoped bookmarks can be
    /// released immediately. Already-temp files (e.g. from paste) are used directly.
    func stageAttachments(_ urls: [URL], errorReporter: ErrorReporter) {
        let tempDir = FileManager.default.temporaryDirectory
        for url in urls {
            let didAccessScope = url.startAccessingSecurityScopedResource()
            defer { if didAccessScope { url.stopAccessingSecurityScopedResource() } }

            if url.path().hasPrefix(tempDir.path()) {
                let thumbnail = generateThumbnail(for: url)
                let staged = StagedAttachment(
                    url: url, filename: url.lastPathComponent, thumbnail: thumbnail
                )
                attachments.append(staged)
                continue
            }

            let dest = tempDir.appending(
                path: UUID().uuidString + "-" + url.lastPathComponent
            )
            do {
                try FileManager.default.copyItem(at: url, to: dest)
            } catch {
                RelayLog.messaging.error("File copy failed filename=\(url.lastPathComponent, privacy: .private) error=\(error, privacy: .private)")
                errorReporter.report(
                    .fileCopyFailed(
                        filename: url.lastPathComponent, reason: error.localizedDescription
                    )
                )
                continue
            }

            let thumbnail = generateThumbnail(for: dest)
            let staged = StagedAttachment(
                url: dest, filename: url.lastPathComponent, thumbnail: thumbnail
            )
            attachments.append(staged)
        }
    }

    /// Downloads and sends a GIF via the attachment pipeline.
    func sendGIF(
        _ gif: GIFSearchResult,
        using viewModel: TimelineViewModel,
        gifSearchService: any GIFSearchServiceProtocol,
        errorReporter: ErrorReporter,
        onScrollToBottom: (() -> Void)? = nil
    ) {
        let replyEventId = replyingTo?.eventId.value
        replyingTo = nil
        onScrollToBottom?()
        Task {
            if let url = gif.onsentURL {
                await gifSearchService.registerAction(url: url)
            }

            let data: Data
            do {
                data = try await gifSearchService.downloadGIF(url: gif.originalURL)
            } catch {
                errorReporter.report(
                    .fileCopyFailed(filename: "GIF", reason: error.localizedDescription)
                )
                return
            }

            let filename = "\(gif.id).gif"
            let tempURL = FileManager.default.temporaryDirectory.appending(path: filename)
            do {
                try data.write(to: tempURL)
            } catch {
                errorReporter.report(
                    .fileCopyFailed(filename: filename, reason: error.localizedDescription)
                )
                return
            }

            await viewModel.sendAttachment(url: tempURL, caption: nil, inReplyTo: replyEventId)
        }
    }

    /// Sends a sticker from the picker, as a reply when one is pending.
    func sendSticker(
        _ image: ImagePackImage,
        shortcode: String,
        using viewModel: TimelineViewModel,
        onScrollToBottom: (() -> Void)? = nil
    ) {
        let replyEventId = replyingTo?.eventId.value
        replyingTo = nil
        onScrollToBottom?()
        Task {
            await viewModel.sendSticker(image, shortcode: shortcode, inReplyTo: replyEventId)
        }
    }

    // MARK: - Drop Handling

    /// UTTypes accepted for drag-and-drop into the compose bar or timeline.
    ///
    /// Covers file URLs, file promises, and raw image data so that screenshots
    /// dragged from the macOS floating preview are accepted alongside Finder files.
    static let dropTypes: [UTType] = [.fileURL, .image]

    /// Processes drop providers, handling both file URLs and raw image data.
    ///
    /// File URLs are staged directly. For raw image data (e.g. a screenshot
    /// dragged from the macOS floating preview), the data is written to a temp
    /// file before staging. This mirrors the behaviour of ``PasteHandler``.
    func handleDropProviders(
        _ providers: [NSItemProvider],
        errorReporter: ErrorReporter
    ) {
        for provider in providers {
            // Prefer file URL — covers Finder drags and saved files.
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadDataRepresentation(
                    forTypeIdentifier: UTType.fileURL.identifier
                ) { data, error in
                    guard let data,
                          let url = URL(dataRepresentation: data, relativeTo: nil, isAbsolute: true)
                    else {
                        if let error {
                            RelayLog.messaging.error("URL load failed error=\(error.localizedDescription, privacy: .private)")
                        }
                        return
                    }
                    Task { @MainActor in
                        self.stageAttachments([url], errorReporter: errorReporter)
                    }
                }
                continue
            }

            // Fall back to raw image data (screenshots, "Copy Image" drags).
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                loadDroppedImage(from: provider, errorReporter: errorReporter)
                continue
            }
        }
    }

    /// Loads raw image data from an `NSItemProvider` and stages it as an attachment.
    ///
    /// Tries concrete image formats in preference order before falling back to
    /// TIFF (macOS's generic image pasteboard type), which is converted to PNG.
    private func loadDroppedImage(
        from provider: NSItemProvider,
        errorReporter: ErrorReporter
    ) {
        // Concrete types in preference order; TIFF last because it needs conversion.
        let imageTypes: [(type: UTType, ext: String)] = [
            (.png, ".png"),
            (.jpeg, ".jpg"),
            (.gif, ".gif"),
            (.webP, ".webp"),
            (.heic, ".heic"),
            (.tiff, ".png"),
        ]

        // Find the first concrete type the provider can supply.
        guard let match = imageTypes.first(where: {
            provider.hasItemConformingToTypeIdentifier($0.type.identifier)
        }) else { return }

        provider.loadDataRepresentation(
            forTypeIdentifier: match.type.identifier
        ) { data, error in
            guard let rawData = data else {
                if let error {
                    RelayLog.messaging.error("Dropped image load failed error=\(error.localizedDescription, privacy: .private)")
                }
                return
            }

            let fileData: Data
            if match.type == .tiff {
                guard let rep = NSBitmapImageRep(data: rawData),
                      let png = rep.representation(using: .png, properties: [:])
                else { return }
                fileData = png
            } else {
                fileData = rawData
            }

            let tempURL = FileManager.default.temporaryDirectory
                .appending(path: UUID().uuidString + "-Dropped Image" + match.ext)
            do {
                try fileData.write(to: tempURL)
            } catch {
                RelayLog.messaging.error("Dropped image write failed error=\(error, privacy: .private)")
                return
            }

            Task { @MainActor in
                let thumbnail = self.generateThumbnail(for: tempURL)
                let staged = StagedAttachment(
                    url: tempURL,
                    filename: tempURL.lastPathComponent,
                    thumbnail: thumbnail
                )
                self.attachments.append(staged)
            }
        }
    }

    // MARK: - Private Helpers

    /// Generates a small thumbnail for image files, or `nil` for other types.
    private func generateThumbnail(for url: URL) -> NSImage? {
        let utType = UTType(filenameExtension: url.pathExtension) ?? .data
        guard utType.conforms(to: .image) else { return nil }
        guard let image = NSImage(contentsOf: url) else { return nil }
        let maxDimension: CGFloat = 160
        let size = image.size
        let scale = min(maxDimension / size.width, maxDimension / size.height, 1.0)
        let targetSize = NSSize(width: size.width * scale, height: size.height * scale)
        return NSImage(size: targetSize, flipped: false) { rect in
            image.draw(in: rect)
            return true
        }
    }

    /// Converts the draft text + member and room capsules into Matrix.to links.
    ///
    /// Builds the result in a single forward pass: the original text is
    /// copied segment-by-segment, and each mention's user ID is replaced
    /// with a Matrix.to markdown link inline. Because the output is built
    /// sequentially and the original text is only read (never searched
    /// after mutation), duplicate mentions of the same user are each
    /// substituted exactly once.
    func markdownWithMentions() -> String {
        guard !mentions.isEmpty || !roomMentions.isEmpty else { return text }

        // Locate tracked capsule identifiers in the plain-text draft.
        var ranges: [(range: Range<String.Index>, markdown: String)] = []
        var searchStarts: [String: String.Index] = [:]
        let references = mentions.map {
            (identifier: $0.userId, displayName: $0.displayName)
        } + roomMentions.map {
            (identifier: $0.roomId, displayName: $0.displayName)
        }
        for reference in references {
            var searchStart = searchStarts[reference.identifier] ?? text.startIndex
            var found: Range<String.Index>?
            while let range = text.range(of: reference.identifier, range: searchStart..<text.endIndex) {
                searchStart = range.upperBound
                if !text[..<range.lowerBound].hasSuffix("https://matrix.to/#/") {
                    found = range
                    break
                }
            }
            guard let range = found else { continue }
            searchStarts[reference.identifier] = range.upperBound
            let destination = "https://matrix.to/#/\(reference.identifier)"
            ranges.append((
                range,
                "[\(reference.displayName)](\(destination))"
            ))
        }
        ranges.sort { $0.range.lowerBound < $1.range.lowerBound }

        // Build the markdown string in a single forward pass.
        var result = ""
        var cursor = text.startIndex
        for (range, markdown) in ranges {
            result += text[cursor..<range.lowerBound]
            result += markdown
            cursor = range.upperBound
        }
        result += text[cursor..<text.endIndex]
        return result
    }

    /// Serializes the draft once, before it enters the common send/edit pipeline.
    func messageContent() -> MessageContent {
        let attributed = mode == .richText ? currentRichText() : nil
        var userIds = Set(mentions.filter { text.contains($0.userId) }.map(\.userId))
        if let attributed {
            attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attrs, _, _ in
                if let id = attrs[.mentionTargetID] as? String { userIds.insert(id) }
                if let url = attrs[.link] as? URL {
                    for mention in self.mentions where url.absoluteString.contains(mention.userId) {
                        userIds.insert(mention.userId)
                    }
                }
            }
        }
        let mentions = userIds.isEmpty ? nil : Mentions(userIds: userIds.map(UserId.init(unchecked:)))
        switch mode {
        case .plainText:
            return .text(text, mentions: mentions)
        case .markdown:
            return .markdown(markdownWithMentions().trimmingCharacters(in: .whitespacesAndNewlines), mentions: mentions)
        case .richText:
            let attributed = attributed ?? NSAttributedString(string: text)
            return .html(
                ComposeFormatting.plainText(from: attributed).trimmingCharacters(in: .whitespacesAndNewlines),
                formattedBody: ComposeFormatting.html(from: attributed),
                mentions: mentions)
        }
    }

    /// Converts a nonempty draft deliberately; the mode selector confirms this first.
    func switchMode(to newMode: ComposeMode) {
        guard newMode != mode else { return }
        if mode == .richText {
            let attributed = currentRichText()
            text = newMode == .markdown
                ? ComposeFormatting.markdown(from: attributed)
                : ComposeFormatting.plainText(from: attributed)
        } else if mode == .markdown && newMode != .markdown {
            let rendered = NSAttributedString(matrixMarkdown: text)
            text = rendered.string
            richText = newMode == .richText ? rendered : nil
        }
        if newMode != .richText { richText = nil }
        mode = newMode
        shouldFocusTextField = true
    }

    /// A mode chosen in the composer becomes the room's default for future drafts.
    func chooseMode(_ newMode: ComposeMode, for roomId: String) {
        switchMode(to: newMode)
        defaultMode = newMode
        var overrides = RoomBehaviorStore.shared.overrides(for: roomId)
        overrides.composeMode = newMode.rawValue
        RoomBehaviorStore.shared.setOverrides(overrides, for: roomId)
    }

    private func currentRichText() -> NSAttributedString {
        if let snapshot = snapshotRichTextHandler?(),
           ComposeFormatting.draftText(from: snapshot) == text {
            return snapshot
        }
        if let richText, ComposeFormatting.draftText(from: richText) == text {
            return richText
        }
        return NSAttributedString(string: text)
    }

    func restoreDefaultMode() {
        mode = defaultMode
    }

    /// Returns the SF Symbol name for a file's UTType.
    static func iconName(for url: URL) -> String {
        let utType = UTType(filenameExtension: url.pathExtension) ?? .data
        if utType.conforms(to: .image) { return "photo" }
        if utType.conforms(to: .movie) || utType.conforms(to: .video) { return "film" }
        if utType.conforms(to: .audio) { return "waveform" }
        return "doc"
    }
}
