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
import Testing

@testable import Relay

@Suite @MainActor
struct ComposeFormattingTests {
    @Test func modesProduceDistinctWireContents() {
        let compose = ComposeViewModel()
        compose.text = "-- **literal** \"quote\""

        compose.mode = .plainText
        let plain = compose.messageContent()
        #expect(plain.body == compose.text)
        #expect(plain.formattedBody == nil)

        compose.mode = .markdown
        let markdown = compose.messageContent()
        #expect(markdown.body == compose.text)
        #expect(markdown.formattedBody?.contains("<strong>literal</strong>") == true)

        compose.mode = .richText
        let rich = compose.messageContent()
        #expect(rich.body == compose.text)
        #expect(rich.formattedBody?.contains("**literal**") == true)
        #expect(rich.formattedBody?.contains("&quot;quote&quot;") == true)
        #expect(RoomRowData.preview(for: plain) == compose.text)
    }

    @Test func richFormattingSerializesSupportedStyles() throws {
        let font = NSFont.systemFont(ofSize: 14)
        let bold = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(.bold), size: 14) ?? font
        let attributed = NSAttributedString(string: "A & B", attributes: [
            .font: bold, .underlineStyle: NSUnderlineStyle.single.rawValue,
            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
            .link: try #require(URL(string: "https://example.org/?a=1&b=2")),
        ])
        #expect(ComposeFormatting.html(from: attributed) ==
            "<a href=\"https://example.org/?a=1&amp;b=2\"><strong><u><del>A &amp; B</del></u></strong></a>")
    }

    @Test func selectionOnlyHighlightsStylesSharedByAllCharacters() {
        let font = NSFont.systemFont(ofSize: 14)
        let bold = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(.bold), size: 14) ?? font
        let text = NSMutableAttributedString(string: "ab", attributes: [.font: font])
        text.addAttributes([.font: bold, .underlineStyle: NSUnderlineStyle.single.rawValue],
                           range: NSRange(location: 0, length: 1))
        text.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue,
                          range: NSRange(location: 1, length: 1))

        let selected = ComposeFormatting.activeFormats(
            in: text, selection: NSRange(location: 0, length: 2), typingAttributes: [:])
        #expect(selected == [.underline])
        let insertion = ComposeFormatting.activeFormats(
            in: text, selection: NSRange(location: 0, length: 0),
            typingAttributes: [.font: bold])
        #expect(insertion == [.bold])
    }

    @Test func roomModeOverrideIsNotAnEmptyOverride() {
        var overrides = RoomBehaviorOverrides()
        #expect(overrides.isEmpty)
        overrides.composeMode = ComposeMode.plainText.rawValue
        #expect(!overrides.isEmpty)
    }

    @Test func existingRoomOverridesDecodeWithRichTextDefault() throws {
        let overrides = try JSONDecoder().decode(RoomBehaviorOverrides.self, from: Data("{}".utf8))
        #expect(overrides.composeMode == nil)
    }

    @Test func switchingFromMarkdownConvertsVisibleText() {
        let compose = ComposeViewModel()
        compose.mode = .markdown
        compose.text = "**bold**"
        compose.switchMode(to: .plainText)
        #expect(compose.text == "bold")
        #expect(compose.messageContent().formattedBody == nil)
    }

    @Test func chosenRoomModeSurvivesSendingAndReopening() {
        let roomId = "!compose-mode-\(UUID().uuidString):example.org"
        let store = RoomBehaviorStore.shared
        defer { store.setOverrides(.init(), for: roomId) }
        var overrides = RoomBehaviorOverrides()
        overrides.showMediaPreviews = false
        store.setOverrides(overrides, for: roomId)

        let compose = ComposeViewModel()
        compose.chooseMode(.plainText, for: roomId)
        compose.text = "-- \"literal\""
        #expect(compose.messageContent().body == compose.text)
        #expect(compose.messageContent().formattedBody == nil)
        compose.text = ""
        compose.restoreDefaultMode() // Sending clears the draft and restores its default.
        #expect(compose.mode == .plainText)
        #expect(ComposeDraftStore().draft(for: roomId).mode == .plainText)
        #expect(store.overrides(for: roomId).showMediaPreviews == false)

        compose.chooseMode(.richText, for: roomId)
        #expect(ComposeDraftStore().draft(for: roomId).mode == .richText)
    }

    @Test func globalDefaultAppliesWithoutRoomOverrideAndPreservesDrafts() throws {
        let suite = "compose-default-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let roomId = "!compose-default-\(UUID().uuidString):example.org"
        let store = RoomBehaviorStore.shared
        defer { store.setOverrides(.init(), for: roomId) }

        let drafts = ComposeDraftStore(defaults: defaults)
        #expect(drafts.draft(for: roomId).mode == .richText)

        defaults.set(ComposeMode.markdown.rawValue, forKey: ComposeMode.defaultKey)
        let compose = drafts.draft(for: roomId)
        #expect(compose.mode == .markdown)
        compose.text = "unfinished"
        defaults.set(ComposeMode.plainText.rawValue, forKey: ComposeMode.defaultKey)
        #expect(drafts.draft(for: roomId).mode == .markdown)
        #expect(compose.defaultMode == .plainText)
        compose.text = ""
        #expect(drafts.draft(for: roomId).mode == .plainText)

        compose.chooseMode(.richText, for: roomId)
        #expect(drafts.draft(for: roomId).mode == .richText)
        #expect(ComposeDraftStore(defaults: defaults).draft(for: roomId).mode == .richText)
    }

    @Test func linkedMentionIsNotReplacedInsideItsOwnURL() {
        let compose = ComposeViewModel()
        compose.mode = .markdown
        compose.mentions = [Mention(userId: "@alice:example.org", displayName: "Alice")]
        compose.text = "[Alice](https://matrix.to/#/@alice:example.org)"
        #expect(compose.markdownWithMentions() == compose.text)
        #expect(compose.messageContent().mentions?.userIds?.map(\.value) == ["@alice:example.org"])
    }
}
