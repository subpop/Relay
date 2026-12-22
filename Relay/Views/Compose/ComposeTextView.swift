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
import SwiftUI

/// An `NSViewRepresentable` wrapping an `NSTextView` with inline mention pill support.
///
/// ``ComposeTextView`` hosts ``PillTextAttachment`` pills rendered as live
/// inline views. It supports:
/// - Return to send, Shift+Return for newline
/// - Arrow key / Tab / Escape navigation for mention suggestions
/// - Atomic deletion of pill attachments
/// - Auto-sizing height (1–5 lines, scrollable beyond)
/// - Placeholder text when empty
///
/// Height is reported via the `onHeightChange` callback after every text
/// edit. The parent view should use `.frame(height:)` to size this view.
struct ComposeTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var richText: NSAttributedString?
    @Binding var activeFormats: Set<ComposeFormat>
    var mode: ComposeMode
    @Binding var snapshotRichTextHandler: (() -> NSAttributedString?)?
    @Binding var formatSelectionHandler: ((_ format: ComposeFormat, _ url: URL?) -> Void)?
    @Binding var mentionQuery: String?
    @Binding var roomMentionQuery: String?
    /// Set by the representable on creation; the owner can call this closure
    /// to insert a mention pill at the current `@query` position.
    @Binding var insertMentionHandler: ((_ userId: String, _ displayName: String) -> Void)?
    /// Set by the representable to insert a room capsule at the current `#query` position.
    @Binding var insertRoomMentionHandler: ((_ roomId: String, _ displayName: String) -> Void)?
    /// Set by the representable alongside ``insertMentionHandler``; the owner
    /// can call this closure to open the system emoji picker for the field.
    @Binding var showEmojiPaletteHandler: (() -> Void)?
    var onSubmit: () -> Void
    var onCancel: (() -> Void)?
    var onHeightChange: ((CGFloat) -> Void)?
    var onMentionNavigateUp: (() -> Void)?
    var onMentionNavigateDown: (() -> Void)?
    var onMentionConfirm: (() -> Bool)?
    @Binding var shouldFocus: Bool
    var appActions: AppActions? = nil
    var onLink: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> ComposeScrollView {
        // Use the default NSTextView initializer which creates a TextKit 2 stack
        // (NSTextLayoutManager). This enables TextKit 2 attachment rendering
        // for inline pill images.
        let textView = ComposeInputTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
        textView.writingToolsBehavior = .none
        textView.textContainer?.lineFragmentPadding = 4
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.size = NSSize(width: 200, height: CGFloat.greatestFiniteMagnitude)
        textView.isRichText = true
        textView.allowsUndo = true
        textView.isEditable = true
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.font = MessageTextScale.baseFont
        textView.typingAttributes = [
            .font: MessageTextScale.baseFont,
            .foregroundColor: NSColor.textColor,
        ]
        textView.delegate = context.coordinator
        textView.keyDelegate = context.coordinator
        context.coordinator.lastMode = mode
        context.coordinator.configureSubstitutions(on: textView)

        let scrollView = ComposeScrollView()
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.linkedTextView = textView

        context.coordinator.textView = textView
        context.coordinator.startObservingTextScale()

        // Expose the mention insertion closure to the parent view.
        // Safe to assign synchronously because `insertMentionHandler` is
        // @ObservationIgnored, so this write cannot invalidate the view graph.
        let coordinator = context.coordinator
        self.insertMentionHandler = { [weak coordinator] userId, displayName in
            coordinator?.insertMention(userId: userId, displayName: displayName)
        }
        self.insertRoomMentionHandler = { [weak coordinator] roomId, displayName in
            coordinator?.insertRoomMention(roomId: roomId, displayName: displayName)
        }
        self.showEmojiPaletteHandler = { [weak coordinator] in
            coordinator?.showEmojiPalette()
        }
        self.snapshotRichTextHandler = { [weak coordinator] in
            coordinator?.textView?.textStorage.map(NSAttributedString.init(attributedString:))
        }
        self.formatSelectionHandler = { [weak coordinator] format, url in
            coordinator?.apply(format, url: url)
        }
        // cachedHeight's stored-property default is seeded at the unscaled
        // system font size; recompute it now that `font` is set to the
        // persisted zoom scale so a launch at a non-default zoom doesn't
        // report a too-short initial height.
        textView.recalculateHeight()
        let heightCallback = onHeightChange
        let initialHeight = textView.cachedHeight
        Task { @MainActor in
            heightCallback?(initialHeight)
        }

        // Restore spell check preferences.
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "relay.continuousSpellChecking") != nil {
            textView.isContinuousSpellCheckingEnabled = defaults.bool(forKey: "relay.continuousSpellChecking")
        }
        if defaults.object(forKey: "relay.grammarChecking") != nil {
            textView.isGrammarCheckingEnabled = defaults.bool(forKey: "relay.grammarChecking")
        }

        return scrollView
    }

    func updateNSView(_ scrollView: ComposeScrollView, context: Context) {
        context.coordinator.parent = self

        // Always re-establish the mention insertion handler so it
        // points at the current coordinator. The handler can become
        // stale in two ways:
        //  1. The backing ComposeViewModel was replaced by the draft
        //     store (nil handler on the new instance).
        //  2. The user switched away and back; the draft store keeps
        //     the old ComposeViewModel whose handler holds a dead weak
        //     reference to the previous (deallocated) coordinator.
        // Safe to assign synchronously because `insertMentionHandler`
        // is @ObservationIgnored, so this write cannot invalidate the
        // view graph.
        let coordinator = context.coordinator
        self.insertMentionHandler = { [weak coordinator] userId, displayName in
            coordinator?.insertMention(userId: userId, displayName: displayName)
        }
        self.insertRoomMentionHandler = { [weak coordinator] roomId, displayName in
            coordinator?.insertRoomMention(roomId: roomId, displayName: displayName)
        }
        self.showEmojiPaletteHandler = { [weak coordinator] in
            coordinator?.showEmojiPalette()
        }
        self.snapshotRichTextHandler = { [weak coordinator] in
            coordinator?.textView?.textStorage.map(NSAttributedString.init(attributedString:))
        }
        self.formatSelectionHandler = { [weak coordinator] format, url in
            coordinator?.apply(format, url: url)
        }

        guard let textView = scrollView.linkedTextView else { return }
        if context.coordinator.lastMode != mode {
            context.coordinator.configureSubstitutions(on: textView)
            Task { @MainActor [weak coordinator] in
                coordinator?.refreshFormattingState()
            }
        }

        if shouldFocus {
            textView.window?.makeFirstResponder(textView)
            // Defer state reset to avoid modifying a binding during view update.
            Task { @MainActor in
                self.shouldFocus = false
            }
        }

        // A user edit already changed NSTextStorage. A programmatic reset or
        // mode conversion still needs to reach it, even in the same update.
        let currentPlain = context.coordinator.plainText(from: textView.textStorage!)
        let modeChanged = context.coordinator.lastMode != mode
        context.coordinator.lastMode = mode
        if context.coordinator.didPushTextChange {
            context.coordinator.didPushTextChange = false
            if currentPlain == text && !modeChanged { return }
        }
        if currentPlain != text || modeChanged {
            let font = Coordinator.composeFontForText(text)
            let storage = textView.textStorage!
            storage.beginEditing()
            if mode == .richText, let richText,
               modeChanged || richText.string == text {
                storage.setAttributedString(richText)
            } else {
                storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
                storage.setAttributes([
                    .font: font,
                    .foregroundColor: NSColor.textColor,
                ], range: NSRange(location: 0, length: storage.length))
            }
            storage.endEditing()
            textView.typingAttributes = [
                .font: font,
                .foregroundColor: NSColor.textColor,
            ]
            textView.recalculateHeight()
            // Defer to the next main actor turn to avoid
            // "Modifying state during view update".
            let height = textView.cachedHeight
            let callback = onHeightChange
            Task { @MainActor in
                callback?(height)
            }
        }
    }

    static func dismantleNSView(_ scrollView: ComposeScrollView, coordinator: Coordinator) {
        if coordinator.parent.appActions?.composeFormattingTarget?.owner === coordinator {
            coordinator.parent.appActions?.composeFormattingTarget = nil
        }
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, NSTextViewDelegate, ComposeInputKeyDelegate {
        var parent: ComposeTextView
        weak var textView: ComposeInputTextView?
        var lastMode: ComposeMode?
        private var substitutionDefaults: (dashes: Bool, quotes: Bool, text: Bool, spelling: Bool, links: Bool)?

        func configureSubstitutions(
            on textView: ComposeInputTextView, defaults: UserDefaults = .standard
        ) {
            if substitutionDefaults == nil {
                substitutionDefaults = (
                    textView.isAutomaticDashSubstitutionEnabled,
                    textView.isAutomaticQuoteSubstitutionEnabled,
                    textView.isAutomaticTextReplacementEnabled,
                    textView.isAutomaticSpellingCorrectionEnabled,
                    textView.isAutomaticLinkDetectionEnabled)
            }
            guard let initial = substitutionDefaults else { return }
            let literal = parent.mode != .richText
            textView.isAutomaticDashSubstitutionEnabled = !literal &&
                (defaults.object(forKey: "NSAutomaticDashSubstitutionEnabled") as? Bool ?? initial.dashes)
            textView.isAutomaticQuoteSubstitutionEnabled = !literal &&
                (defaults.object(forKey: "NSAutomaticQuoteSubstitutionEnabled") as? Bool ?? initial.quotes)
            textView.isAutomaticTextReplacementEnabled = !literal &&
                (defaults.object(forKey: "NSAutomaticTextReplacementEnabled") as? Bool ?? initial.text)
            textView.isAutomaticSpellingCorrectionEnabled = !literal &&
                (defaults.object(forKey: "NSAutomaticSpellingCorrectionEnabled") as? Bool ?? initial.spelling)
            textView.isAutomaticLinkDetectionEnabled = !literal &&
                (defaults.object(forKey: "NSAutomaticLinkDetectionEnabled") as? Bool ?? initial.links)
        }

        func apply(_ format: ComposeFormat, url: URL?) {
            guard parent.mode == .richText, let textView, let storage = textView.textStorage else { return }
            let range = textView.selectedRange()
            let active = ComposeFormatting.activeFormats(
                in: storage, selection: range, typingAttributes: textView.typingAttributes
            ).contains(format)
            textView.window?.makeFirstResponder(textView)
            textView.setSelectedRange(range)
            if format == .link {
                guard range.length > 0, let url else { return }
                storage.addAttribute(.link, value: url, range: range)
            } else if range.length == 0 {
                var attrs = textView.typingAttributes
                set(format, enabled: !active, in: &attrs)
                textView.typingAttributes = attrs
            } else {
                var segments: [([NSAttributedString.Key: Any], NSRange)] = []
                storage.enumerateAttributes(in: range) { attrs, subrange, _ in
                    segments.append((attrs, subrange))
                }
                for (attrs, subrange) in segments {
                    var updated = attrs
                    set(format, enabled: !active, in: &updated)
                    storage.addAttributes(updated, range: subrange)
                }
            }
            textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        }

        private func set(_ format: ComposeFormat, enabled: Bool, in attrs: inout [NSAttributedString.Key: Any]) {
            switch format {
            case .bold, .italic:
                let font = attrs[.font] as? NSFont ?? MessageTextScale.baseFont
                var traits = font.fontDescriptor.symbolicTraits
                let trait: NSFontDescriptor.SymbolicTraits = format == .bold ? .bold : .italic
                if enabled { traits.insert(trait) } else { traits.remove(trait) }
                let descriptor = font.fontDescriptor.withSymbolicTraits(traits)
                attrs[.font] = NSFont(descriptor: descriptor, size: font.pointSize) ?? font
            case .underline, .strikethrough:
                let key: NSAttributedString.Key = format == .underline ? .underlineStyle : .strikethroughStyle
                attrs[key] = enabled ? NSUnderlineStyle.single.rawValue : 0
            case .link:
                break
            }
        }

        func refreshFormattingState() {
            guard let textView, let storage = textView.textStorage else { return }
            let formats = parent.mode == .richText
                ? ComposeFormatting.activeFormats(
                    in: storage, selection: textView.selectedRange(),
                    typingAttributes: textView.typingAttributes
                ) : []
            if parent.activeFormats != formats { parent.activeFormats = formats }
            let actions = parent.appActions
            if parent.mode == .richText, textView.window?.firstResponder === textView {
                if actions?.composeFormattingTarget?.owner !== self {
                    actions?.composeFormattingTarget = .init(owner: self) { [weak self] format in
                        if format == .link {
                            self?.parent.onLink?()
                        } else {
                            self?.apply(format, url: nil)
                        }
                    }
                }
            } else if actions?.composeFormattingTarget?.owner === self {
                actions?.composeFormattingTarget = nil
            }
        }

        func composeTextViewDidChangeFocus(_ textView: ComposeInputTextView) {
            Task { @MainActor [weak self] in self?.refreshFormattingState() }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            refreshFormattingState()
        }

        /// Set to `true` when the coordinator pushes a text change to prevent
        /// `updateNSView` from re-setting the text storage (avoiding crashes).
        var didPushTextChange = false

        init(parent: ComposeTextView) {
            self.parent = parent
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        /// Re-applies the compose font and re-measures the field whenever the
        /// timeline text-zoom level changes, so the compose bar scales in step
        /// with the conversation.
        func startObservingTextScale() {
            NotificationCenter.default.removeObserver(
                self, name: MessageTextScale.didChangeNotification, object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(textScaleDidChange),
                name: MessageTextScale.didChangeNotification,
                object: nil
            )
        }

        @objc private func textScaleDidChange() {
            guard let textView else { return }
            let font = Coordinator.composeFontForText(parent.text)
            // Preserve rich-text traits while scaling the composer font.
            if parent.mode == .richText, let storage = textView.textStorage {
                applyFont(font, to: storage)
            } else {
                textView.font = font
                textView.typingAttributes[.font] = font
            }
            if let storage = textView.textStorage {
                rescalePillAttachments(in: storage)
                if parent.mode == .richText {
                    parent.richText = NSAttributedString(attributedString: storage)
                }
            }
            textView.recalculateHeight()
            parent.onHeightChange?(textView.cachedHeight)
        }

        /// Rebuilds any inline mention pills at the new base font size so typed
        /// mentions scale with the zoom. A pill's attachment bounds are computed
        /// once at creation, so it doesn't otherwise resize.
        private func rescalePillAttachments(in storage: NSTextStorage) {
            let fullRange = NSRange(location: 0, length: storage.length)
            var replacements: [(NSRange, PillTextAttachment)] = []
            storage.enumerateAttribute(.attachment, in: fullRange, options: []) { value, range, _ in
                guard let old = value as? PillTextAttachment else { return }
                replacements.append((
                    range,
                    PillTextAttachment(
                        userId: old.userId, displayName: old.displayName,
                        font: MessageTextScale.baseFont, style: old.style,
                        prefixSigil: old.prefixSigil
                    )
                ))
            }
            guard !replacements.isEmpty else { return }
            storage.beginEditing()
            for (range, pill) in replacements {
                storage.addAttribute(.attachment, value: pill, range: range)
            }
            storage.endEditing()
        }

        // MARK: - Plain Text Extraction

        /// Extracts plain text from the text storage, replacing pill attachments
        /// with their user ID.
        func plainText(from storage: NSTextStorage) -> String {
            var result = ""
            storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attrs, range, _ in
                if let attachment = attrs[.attachment] as? PillTextAttachment {
                    result += attachment.userId
                } else {
                    result += (storage.string as NSString).substring(with: range)
                }
            }
            return result
        }

        // MARK: - NSTextViewDelegate

        /// The font size used for emoji-only compose text.
        private static let emojiFontSize: CGFloat = 40

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            let storage = textView.textStorage!

            // Sync plain text to the binding.
            let newText = plainText(from: storage)
            didPushTextChange = newText != parent.text
            parent.text = newText

            // Switch to a larger font when the draft is emoji-only.
            let font = Self.composeFontForText(newText)
            if parent.mode != .richText {
                textView.typingAttributes = [
                    .font: font,
                    .foregroundColor: NSColor.textColor,
                ]
            }
            applyFont(font, to: storage)
            parent.richText = parent.mode == .richText
                ? NSAttributedString(attributedString: storage) : nil
            refreshFormattingState()

            // Detect mention query based on cursor position.
            let cursorPosition = textView.selectedRange().location
            detectMentionQuery(in: storage, cursorPosition: cursorPosition)

            textView.recalculateHeight()
            parent.onHeightChange?(textView.cachedHeight)
        }

        /// Returns the appropriate compose font: large for emoji-only text, normal otherwise.
        static func composeFontForText(_ text: String) -> NSFont {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed.isEmojiOnly {
                return .systemFont(ofSize: emojiFontSize * MessageTextScale.scale)
            }
            return MessageTextScale.baseFont
        }

        /// Applies a font to the entire text storage, skipping pill attachments.
        private func applyFont(_ font: NSFont, to storage: NSTextStorage) {
            let fullRange = NSRange(location: 0, length: storage.length)
            guard fullRange.length > 0 else { return }
            storage.beginEditing()
            storage.enumerateAttributes(in: fullRange) { attrs, range, _ in
                // Don't change the font on pill attachments.
                if attrs[.attachment] is PillTextAttachment { return }
                let traits = (attrs[.font] as? NSFont)?.fontDescriptor.symbolicTraits ?? []
                let descriptor = font.fontDescriptor.withSymbolicTraits(traits)
                storage.addAttribute(.font, value: NSFont(descriptor: descriptor, size: font.pointSize) ?? font, range: range)
            }
            storage.endEditing()
        }

        func textView(
            _ textView: NSTextView,
            shouldChangeTextIn affectedCharRange: NSRange,
            replacementString: String?
        ) -> Bool {
            // During IME composition the system must have full control over
            // text replacements; skip the pill-protection logic entirely.
            if textView.hasMarkedText() { return true }

            guard let storage = textView.textStorage else { return true }

            // Collect every pill attachment that intersects the edit range.
            var partialPillRange: NSRange?
            storage.enumerateAttribute(
                .attachment,
                in: NSRange(location: 0, length: storage.length)
            ) { value, range, stop in
                guard value is PillTextAttachment else { return }
                let intersection = NSIntersectionRange(affectedCharRange, range)
                guard intersection.length > 0 else { return }

                // If the edit fully contains this pill, no special handling
                // is needed — the pill will be removed as part of the
                // standard text replacement (e.g. Cmd+A then Delete).
                let editContainsPill =
                    affectedCharRange.location <= range.location
                    && NSMaxRange(affectedCharRange) >= NSMaxRange(range)
                if editContainsPill { return }

                // The edit only partially touches a pill — we need to
                // expand the deletion to the whole pill.
                partialPillRange = range
                stop.pointee = true
            }

            if let partialPillRange {
                // Delete the entire pill instead of partially editing it.
                storage.beginEditing()
                storage.replaceCharacters(in: partialPillRange, with: "")
                storage.endEditing()
                textView.setSelectedRange(NSRange(location: partialPillRange.location, length: 0))
                textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
                return false
            }

            return true
        }

        // MARK: - Key Handling

        func composeTextView(_ textView: ComposeInputTextView, shouldHandleKeyDown event: NSEvent) -> Bool {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            // Return key handling
            if event.keyCode == 36 { // Return
                if flags.contains(.shift) {
                    // Shift+Return → insert newline
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                if parent.mentionQuery != nil || parent.roomMentionQuery != nil {
                    // Return with mention popup → confirm selection.
                    // If there are no suggestions the confirm is a no-op;
                    // fall through to send instead of swallowing the key.
                    if parent.onMentionConfirm?() == true {
                        return true
                    }
                }
                // Plain Return (or no suggestions) → send
                parent.onSubmit()
                return true
            }

            // Escape → dismiss mention popup, or cancel reply/edit
            if event.keyCode == 53 {
                if parent.mentionQuery != nil || parent.roomMentionQuery != nil {
                    parent.mentionQuery = nil
                    parent.roomMentionQuery = nil
                    return true
                }
                if let onCancel = parent.onCancel {
                    onCancel()
                    return true
                }
                return false
            }

            // Arrow keys for mention navigation
            if parent.mentionQuery != nil || parent.roomMentionQuery != nil {
                if event.keyCode == 126 { // Up arrow
                    parent.onMentionNavigateUp?()
                    return true
                }
                if event.keyCode == 125 { // Down arrow
                    parent.onMentionNavigateDown?()
                    return true
                }
            }

            return false
        }

        func composeTextViewShouldConfirmOnTab(_ textView: ComposeInputTextView) -> Bool {
            if parent.mentionQuery != nil || parent.roomMentionQuery != nil {
                _ = parent.onMentionConfirm?()
                return true
            }
            return false
        }

        // MARK: - Mention Query Detection

        /// Walks backward from the cursor looking for `@` or `#` preceded by
        /// whitespace or start-of-string, then updates the corresponding query.
        private func detectMentionQuery(in storage: NSTextStorage, cursorPosition: Int) {
            guard cursorPosition > 0 else {
                parent.mentionQuery = nil
                parent.roomMentionQuery = nil
                return
            }

            let string = storage.string as NSString

            // Walk backward from the cursor to find an autocomplete sigil.
            var i = cursorPosition - 1
            while i >= 0 {
                let char = string.character(at: i)
                guard let scalar = Unicode.Scalar(char) else { i -= 1; continue }

                // If we hit whitespace or newline before finding a sigil, stop.
                if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    parent.mentionQuery = nil
                    parent.roomMentionQuery = nil
                    return
                }

                if scalar == Unicode.Scalar("@") || scalar == Unicode.Scalar("#") {
                    // The sigil must be at start or preceded by whitespace.
                    let precededBySpace = i == 0 || {
                        guard let prev = Unicode.Scalar(string.character(at: i - 1)) else { return false }
                        return CharacterSet.whitespacesAndNewlines.contains(prev)
                    }()
                    guard precededBySpace else {
                        parent.mentionQuery = nil
                        parent.roomMentionQuery = nil
                        return
                    }

                    // Ignore sigils inside an existing capsule.
                    var insidePill = false
                    storage.enumerateAttribute(
                        .attachment,
                        in: NSRange(location: i, length: 1)
                    ) { value, _, _ in
                        if value is PillTextAttachment { insidePill = true }
                    }
                    guard !insidePill else {
                        parent.mentionQuery = nil
                        parent.roomMentionQuery = nil
                        return
                    }

                    let queryStart = i + 1
                    let query = string.substring(
                        with: NSRange(location: queryStart, length: cursorPosition - queryStart)
                    )
                    if scalar == Unicode.Scalar("@") {
                        parent.mentionQuery = query
                        parent.roomMentionQuery = nil
                    } else {
                        parent.roomMentionQuery = query
                        parent.mentionQuery = nil
                    }
                    return
                }

                i -= 1
            }

            parent.mentionQuery = nil
            parent.roomMentionQuery = nil
        }

        // MARK: - Mention Insertion

        /// Inserts a mention pill at the current `@query` position.
        ///
        /// Replaces the `@query` text with a ``PillTextAttachment`` character
        /// that renders as an inline pill. Adds `.mentionTargetID` and
        /// `.mentionDisplayName` attributes for later extraction.
        /// Opens the system emoji picker, which inserts into the first
        /// responder of the key window.
        var presentEmojiPalette: () -> Void = { NSApp.orderFrontCharacterPalette(nil) }

        private var windowKeyObserver: NSObjectProtocol?

        /// Focuses the field and opens the system emoji picker. When the
        /// window is not key yet, such as while the plus menu's popover is
        /// closing, waits until it is, so the emoji go into this field.
        func showEmojiPalette() {
            guard let textView, let window = textView.window else { return }
            if let windowKeyObserver {
                NotificationCenter.default.removeObserver(windowKeyObserver)
                self.windowKeyObserver = nil
            }
            guard window.isKeyWindow else {
                windowKeyObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.showEmojiPalette() }
                }
                return
            }
            window.makeFirstResponder(textView)
            presentEmojiPalette()
        }

        func insertMention(userId: String, displayName: String) {
            insertPill(
                identifier: userId, displayName: displayName,
                trigger: "@", prefixSigil: "@"
            )
        }

        func insertRoomMention(roomId: String, displayName: String) {
            insertPill(
                identifier: roomId, displayName: displayName,
                trigger: "#", prefixSigil: "#"
            )
        }

        private func insertPill(
            identifier: String,
            displayName: String,
            trigger: Character,
            prefixSigil: Character
        ) {
            guard let textView, let storage = textView.textStorage else { return }
            let nsString = storage.string as NSString
            let cursorPosition = textView.selectedRange().location

            // Find the sigil that started this query by walking backward from the cursor.
            var triggerIndex: Int?
            var i = cursorPosition - 1
            while i >= 0 {
                let char = nsString.character(at: i)
                guard let scalar = Unicode.Scalar(char) else { i -= 1; continue }
                if String(scalar) == String(trigger) {
                    let precededBySpace = i == 0 || {
                        guard let prev = Unicode.Scalar(nsString.character(at: i - 1)) else { return false }
                        return CharacterSet.whitespacesAndNewlines.contains(prev)
                    }()
                    if precededBySpace {
                        triggerIndex = i
                    }
                    break
                }
                if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    break
                }
                i -= 1
            }

            guard let triggerIndex else { return }
            let replaceRange = NSRange(location: triggerIndex, length: cursorPosition - triggerIndex)

            let font = textView.font ?? .systemFont(ofSize: NSFont.systemFontSize)
            let attachment = PillTextAttachment(
                userId: identifier, displayName: displayName, font: font,
                style: .compose, prefixSigil: prefixSigil
            )

            let attachmentString = NSMutableAttributedString(attachment: attachment)
            attachmentString.addAttributes([
                .mentionTargetID: identifier,
                .mentionDisplayName: displayName,
                .font: font,
                .foregroundColor: NSColor.textColor,
            ], range: NSRange(location: 0, length: attachmentString.length))

            // Add a trailing space so the user can continue typing.
            let trailing = NSAttributedString(string: " ", attributes: [
                .font: font,
                .foregroundColor: NSColor.textColor,
            ])

            let replacement = NSMutableAttributedString()
            replacement.append(attachmentString)
            replacement.append(trailing)

            storage.beginEditing()
            storage.replaceCharacters(in: replaceRange, with: replacement)
            storage.endEditing()

            let newCursor = triggerIndex + replacement.length
            textView.setSelectedRange(NSRange(location: newCursor, length: 0))

            textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        }
    }
}

// MARK: - Key Delegate Protocol

/// Protocol for intercepting key events in the compose text view.
protocol ComposeInputKeyDelegate: AnyObject {
    func composeTextView(_ textView: ComposeInputTextView, shouldHandleKeyDown event: NSEvent) -> Bool
    func composeTextViewShouldConfirmOnTab(_ textView: ComposeInputTextView) -> Bool
    func composeTextViewDidChangeFocus(_ textView: ComposeInputTextView)
}

// MARK: - ComposeScrollView

/// A scroll view that reports its intrinsic content size based on the text view's height.
final class ComposeScrollView: NSScrollView {
    weak var linkedTextView: ComposeInputTextView?

    override var intrinsicContentSize: NSSize {
        guard let textView = linkedTextView else { return super.intrinsicContentSize }
        return textView.intrinsicContentSize
    }
}

// MARK: - ComposeInputTextView

/// An `NSTextView` subclass for the compose bar with key interception,
/// placeholder drawing, and auto-sizing.
final class ComposeInputTextView: NSTextView {
    weak var keyDelegate: ComposeInputKeyDelegate?

    /// Cached content height, updated after every text change.
    /// Initialized to a sensible single-line height (lineHeight + insets).
    private(set) var cachedHeight: CGFloat = MessageTextScale.baseFontSize * 1.2 + 16
    private var isRecalculatingHeight = false

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { keyDelegate?.composeTextViewDidChangeFocus(self) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { keyDelegate?.composeTextViewDidChangeFocus(self) }
        return accepted
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: cachedHeight)
    }

    /// Recomputes the content height from the current layout and invalidates
    /// intrinsic content size so SwiftUI picks up the change.
    func recalculateHeight() {
        guard !isRecalculatingHeight else { return }
        isRecalculatingHeight = true
        defer { isRecalculatingHeight = false }

        let insets = textContainerInset
        let lineHeight = (font ?? .systemFont(ofSize: NSFont.systemFontSize)).pointSize * 1.2
        let minHeight = lineHeight + insets.height * 2
        let maxHeight = lineHeight * 5 + insets.height * 2

        let usedHeight: CGFloat
        if let textLayoutManager {
            textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
            usedHeight = textLayoutManager.usageBoundsForTextContainer.height
        } else {
            usedHeight = 0
        }

        let newHeight = min(max(usedHeight + insets.height * 2, minHeight), maxHeight)
        guard newHeight != cachedHeight else { return }
        cachedHeight = newHeight
        invalidateIntrinsicContentSize()
        (enclosingScrollView as? ComposeScrollView)?.invalidateIntrinsicContentSize()
    }

    override func didChangeText() {
        super.didChangeText()
        recalculateHeight()
    }

    /// Re-measures height whenever the view's width changes. This covers
    /// restoring a saved draft: the text can be set before AppKit has
    /// settled the view's real on-screen width, so the initial
    /// `recalculateHeight()` call measures wrapping against a stale width.
    /// Catching later width changes here corrects the cached height once
    /// layout actually settles, without needing to rely on a keystroke.
    override func setFrameSize(_ newSize: NSSize) {
        let oldWidth = frame.width
        super.setFrameSize(newSize)
        if newSize.width != oldWidth {
            recalculateHeight()
        }
    }

    override func keyDown(with event: NSEvent) {
        // When an input method (e.g. the emoji picker) has marked text,
        // let the system handle the key event so Return confirms the
        // selection instead of sending the message.
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }
        if let keyDelegate, keyDelegate.composeTextView(self, shouldHandleKeyDown: event) {
            return
        }
        super.keyDown(with: event)
    }

    override func doCommand(by selector: Selector) {
        if selector == #selector(insertTab(_:)) {
            if let keyDelegate, keyDelegate.composeTextViewShouldConfirmOnTab(self) {
                return
            }
        }
        super.doCommand(by: selector)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            window?.makeFirstResponder(self)
        }
    }

    // MARK: - Paste as plain text

    /// Restrict paste to plain text so styled content from other apps is
    /// stripped. The text view must remain `isRichText = true` for pill
    /// attachments, but user-pasted content should always be unstyled.
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }

    // Persist spell check preferences since the app isn't NSDocument-based.
    override func toggleContinuousSpellChecking(_ sender: Any?) {
        super.toggleContinuousSpellChecking(sender)
        UserDefaults.standard.set(isContinuousSpellCheckingEnabled, forKey: "relay.continuousSpellChecking")
    }

    override func toggleGrammarChecking(_ sender: Any?) {
        super.toggleGrammarChecking(sender)
        UserDefaults.standard.set(isGrammarCheckingEnabled, forKey: "relay.grammarChecking")
    }
}
