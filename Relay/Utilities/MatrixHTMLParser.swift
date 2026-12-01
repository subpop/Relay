// swiftlint:disable file_length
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

// MARK: - Matrix Attributed String Keys

extension NSAttributedString.Key {
    /// Marker attribute for spoiler text (`<span data-mx-spoiler>`).
    /// Value: `Bool`. When `true`, ``MessageTextView`` can implement
    /// tap-to-reveal behavior.
    static let matrixSpoiler = NSAttributedString.Key("matrixSpoiler")

    /// Marks the `\u{FFFC}` placeholder at the start of a blockquote. Value: `Bool`.
    /// ``MessageTextView/applyColorOverrides(_:foreground:linkColor:)`` replaces
    /// the placeholder with a ``QuoteTextAttachment`` at render time.
    static let blockquoteMarker = NSAttributedString.Key("matrixBlockquoteMarker")
}

// MARK: - MessageBlock + Matrix HTML

extension MessageBlock {
    /// Parses a Matrix `formatted_body` into blocks, rendering top-level
    /// `<pre>` elements as code blocks and `<table>` elements as tables.
    /// Returns an empty array when the body has no visible content.
    static func blocks(matrixHTML html: String) -> [MessageBlock] {
        MatrixHTMLParser(html).parseBlocks()
    }
}

// MARK: - NSAttributedString + Matrix HTML

extension NSAttributedString {

    /// Creates an attributed string by parsing a Matrix `org.matrix.custom.html`
    /// formatted message body.
    ///
    /// Supports the subset of HTML tags recommended by the
    /// [Matrix Client-Server API specification](https://spec.matrix.org/latest/client-server-api/#mroommessage-msgtypes):
    ///
    /// **Inline:** `b`, `strong`, `i`, `em`, `u`, `s`, `del`, `code`, `a`, `span`,
    ///             `sub`, `sup`, `br`, `font` (deprecated)
    ///
    /// **Block:** `p`, `div`, `blockquote`, `pre`, `h1`-`h6`, `hr`, `ul`, `ol`, `li`
    ///
    /// Tags outside this set are stripped (their text content is preserved).
    /// The `<mx-reply>` block is removed per the spec.
    ///
    /// - Parameter matrixHTML: The raw HTML string from a `formatted_body` field.
    convenience init?(matrixHTML html: String) {
        let parser = MatrixHTMLParser(html)
        guard let result = parser.parse() else { return nil }
        self.init(attributedString: result)
    }

    /// Creates an attributed string by parsing a Matrix message plain-text
    /// `body` field as Markdown (inline and block level), resolving
    /// `InlinePresentationIntent` attributes into concrete AppKit
    /// fonts/decorations, and linking bare URLs and Matrix identifiers.
    ///
    /// - Parameter matrixMarkdown: The raw body string (not HTML).
    convenience init(matrixMarkdown body: String) {
        let resolved = Self.resolveMarkdown(body)
        self.init(attributedString: resolved)
    }

    /// Parses Markdown (inline and block level), detects bare URLs and Matrix
    /// identifiers, and resolves all `InlinePresentationIntent` attributes
    /// into AppKit font traits and decorations, producing an
    /// `NSAttributedString` ready for rendering.
    ///
    /// Block structure (headings, lists, blockquotes, code blocks) is rebuilt
    /// explicitly because `.full` parsing drops the source newlines between
    /// blocks. Inline HTML in the body stays literal: without a
    /// `formatted_body`, bodies render as Markdown only.
    private static func resolveMarkdown(_ raw: String) -> NSAttributedString {
        // 1. Parse full Markdown into an AttributedString.
        let parsed: AttributedString
        if let md = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .full)
        ) {
            parsed = md
        } else {
            parsed = AttributedString(raw)
        }

        // 2. Split runs into blocks (runs in one block share the same
        //    presentation-intent identities) and rebuild with explicit
        //    newline separators plus list markers.
        var source = AttributedString()
        var styledBlocks: [MarkdownBlock] = []
        var lastIdentities: [Int]?
        for run in parsed.runs.map({ MarkdownRun($0) }) {
            let identities = run.components.map(\.identity)
            if identities != lastIdentities {
                styledBlocks.append(MarkdownBlock(
                    kind: markdownBlockKind(for: run.components), start: 0, end: 0
                ))
                lastIdentities = identities
            }
            styledBlocks[styledBlocks.count - 1].runs.append(run)
        }
        for (index, block) in styledBlocks.enumerated() {
            if index > 0 {
                source.append(AttributedString("\n"))
            }
            styledBlocks[index].start = source.characters.count
            switch block.kind {
            case .thematicBreak:
                // Mirror the HTML `<hr>` rendering (see `case "hr"` below).
                source.append(AttributedString("────────"))
            case .listItem(let ordered, let ordinal, let depth):
                let marker = ordered
                    ? "\(ordinal). " : "\(listBullet(depth: depth)) "
                source.append(AttributedString(marker))
                appendMarkdownRuns(block.runs, from: parsed, to: &source)
            default:
                appendMarkdownRuns(block.runs, from: parsed, to: &source)
            }
            styledBlocks[index].end = source.characters.count
        }

        // 3. Link bare Matrix identifiers (@user:server, #room:server, etc.)
        //    before URL detection: NSDataDetector mistakes the server
        //    portion (e.g. `matrix.org`) for a bare URL and would fragment
        //    the identifier.
        MatrixIdentifierLinker.linkify(&source)

        // 4. Detect bare URLs with NSDataDetector, skipping ranges the
        //    linker already claimed.
        let plainString = String(source.characters)
        if let detector = try? NSDataDetector(
            types: NSTextCheckingResult.CheckingType.link.rawValue
        ) {
            let matches = detector.matches(
                in: plainString,
                range: NSRange(plainString.startIndex..., in: plainString)
            )
            for match in matches {
                guard let urlRange = Range(match.range, in: plainString),
                      let attrRange = Range(urlRange, in: source)
                else { continue }
                if !MatrixIdentifierLinker.hasLink(in: source, range: attrRange) {
                    source[attrRange].link = match.url
                }
            }
        }

        // 5. Bridge to NSAttributedString and resolve InlinePresentationIntent
        //    into concrete AppKit fonts and decorations.
        let baseFont = MessageTextScale.baseFont
        let result = NSMutableAttributedString(attributedString: NSAttributedString(source))
        let fullRange = NSRange(location: 0, length: result.length)

        // Ensure every range has a font.
        result.enumerateAttribute(.font, in: fullRange, options: []) { value, range, _ in
            if value == nil {
                result.addAttribute(.font, value: baseFont, range: range)
            }
        }

        // Resolve InlinePresentationIntent → font traits + decorations.
        result.enumerateAttribute(
            .inlinePresentationIntent, in: fullRange, options: []
        ) { value, range, _ in
            guard let raw = (value as? NSNumber)?.uintValue else { return }
            let intent = InlinePresentationIntent(rawValue: raw)

            if intent.contains(.code) {
                let mono = NSFont.monospacedSystemFont(
                    ofSize: baseFont.pointSize, weight: .regular
                )
                result.addAttribute(.font, value: mono, range: range)
                result.addAttribute(
                    .backgroundColor,
                    value: NSColor.gray.withAlphaComponent(0.12),
                    range: range
                )
            } else {
                var traits: NSFontDescriptor.SymbolicTraits = []
                if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
                if intent.contains(.emphasized) { traits.insert(.italic) }
                if !traits.isEmpty {
                    let desc = baseFont.fontDescriptor.withSymbolicTraits(traits)
                    let font = NSFont(descriptor: desc, size: baseFont.pointSize) ?? baseFont
                    result.addAttribute(.font, value: font, range: range)
                }
            }

            if intent.contains(.strikethrough) {
                result.addAttribute(
                    .strikethroughStyle,
                    value: NSUnderlineStyle.single.rawValue,
                    range: range
                )
            }
        }

        // 6. Apply block-level styling tracked during the rebuild. Consecutive
        //    blockquote blocks from one source quote share one marker.
        let headingScales: [CGFloat] = [1.5, 1.35, 1.2, 1.1, 1.05, 1.0]
        var mergedBlocks: [MarkdownBlock] = []
        for block in styledBlocks {
            if case .blockQuote(let identity) = block.kind,
               let lastIndex = mergedBlocks.indices.last,
               case .blockQuote(let lastIdentity) = mergedBlocks[lastIndex].kind,
               lastIdentity == identity {
                mergedBlocks[lastIndex].end = block.end
            } else {
                mergedBlocks.append(block)
            }
        }
        var quoteInsertions: [(location: Int, range: NSRange)] = []
        for block in mergedBlocks {
            let blockRange = NSRange(
                location: block.start, length: block.end - block.start
            )
            guard blockRange.length > 0 else { continue }
            switch block.kind {
            case .heading(let level):
                let scale = headingScales[min(level - 1, headingScales.count - 1)]
                let headingFont = NSFont.boldSystemFont(
                    ofSize: MessageTextScale.baseFontSize * scale
                )
                result.addAttribute(.font, value: headingFont, range: blockRange)
                let style = NSMutableParagraphStyle()
                style.paragraphSpacingBefore = 6
                style.paragraphSpacing = 2
                result.addAttribute(.paragraphStyle, value: style, range: blockRange)
            case .listItem(let ordered, _, let depth):
                // Re-derive the indent past the marker, mirroring `case "li"`.
                let sampleMarker = ordered ? "0. " : "\u{2022} "
                let markerWidth = (sampleMarker as NSString)
                    .size(withAttributes: [.font: baseFont]).width
                let basePad: CGFloat = 6.0
                let leadingPad = basePad + CGFloat(depth - 1) * 12.0
                let style = NSMutableParagraphStyle()
                style.firstLineHeadIndent = leadingPad
                style.headIndent = leadingPad + markerWidth
                result.addAttribute(.paragraphStyle, value: style, range: blockRange)
            case .blockQuote:
                quoteInsertions.append((block.start, blockRange))
            case .codeBlock:
                // Fenced code runs carry no inline `.code` intent, so the
                // pass above leaves them plain; style the whole block here.
                let mono = NSFont.monospacedSystemFont(
                    ofSize: baseFont.pointSize, weight: .regular
                )
                result.addAttribute(.font, value: mono, range: blockRange)
                result.addAttribute(
                    .backgroundColor,
                    value: NSColor.gray.withAlphaComponent(0.12),
                    range: blockRange
                )
            case .thematicBreak:
                result.addAttribute(.font, value: baseFont, range: blockRange)
                result.addAttribute(
                    .foregroundColor,
                    value: NSColor.separatorColor,
                    range: blockRange
                )
            case .paragraph:
                break
            }
        }
        // Insert quote markers last, latest first, so earlier ranges stay
        // valid. Mirrors `case "blockquote"` including the trailing space.
        for insertion in quoteInsertions.sorted(by: { $0.location > $1.location }) {
            let indent = QuoteTextAttachment.indentWidth(for: baseFont)
            let paraStyle = NSMutableParagraphStyle()
            paraStyle.firstLineHeadIndent = 0
            paraStyle.headIndent = indent
            paraStyle.tailIndent = -indent
            result.addAttribute(
                .paragraphStyle, value: paraStyle, range: insertion.range
            )
            result.insert(NSAttributedString(
                string: "\u{FFFC}",
                attributes: [
                    .font: baseFont,
                    .blockquoteMarker: true,
                    .paragraphStyle: paraStyle
                ]
            ), at: insertion.location)
            result.insert(NSAttributedString(
                string: " ",
                attributes: [.font: baseFont, .paragraphStyle: paraStyle]
            ), at: insertion.location + 1)
        }

        return result
    }

    // MARK: - Markdown Block Model

    /// One `.full`-parsed Markdown run with the attributes the fallback
    /// renderer needs. Captured up front because `AttributedString.Runs.Run`
    /// slices borrow the parsed string.
    private struct MarkdownRun {
        var range: Range<AttributedString.Index>
        var components: [Foundation.PresentationIntent.IntentType]
        var inline: InlinePresentationIntent?
        var link: URL?

        init(_ run: AttributedString.Runs.Run) {
            range = run.range
            components = run.presentationIntent?.components ?? []
            inline = run.inlinePresentationIntent
            link = run.link
        }
    }

    /// One Markdown block plus its character range in the rebuilt string and
    /// the runs to render into it.
    private struct MarkdownBlock {
        enum Kind {
            case paragraph
            case heading(level: Int)
            case listItem(ordered: Bool, ordinal: Int, depth: Int)
            case blockQuote(identity: Int)
            case codeBlock
            case thematicBreak
        }
        var kind: Kind
        var start: Int
        var end: Int
        var runs: [MarkdownRun] = []
    }

    /// Classifies a block from its presentation-intent components
    /// (ordered innermost to outermost).
    private static func markdownBlockKind(
        for components: [Foundation.PresentationIntent.IntentType]
    ) -> MarkdownBlock.Kind {
        for component in components {
            switch component.kind {
            case .codeBlock:
                return .codeBlock
            case .thematicBreak:
                return .thematicBreak
            default:
                break
            }
        }
        var ordinal: Int?
        var isOrdered = false
        var listDepth = 0
        for component in components {
            switch component.kind {
            case .listItem(let itemOrdinal):
                ordinal = itemOrdinal
            case .orderedList:
                isOrdered = true
                listDepth += 1
            case .unorderedList:
                listDepth += 1
            default:
                break
            }
        }
        if let ordinal {
            return .listItem(
                ordered: isOrdered, ordinal: ordinal, depth: max(listDepth, 1)
            )
        }
        for component in components {
            if case .header(let level) = component.kind {
                return .heading(level: min(max(level, 1), 6))
            }
        }
        for component in components {
            if case .blockQuote = component.kind {
                return .blockQuote(identity: component.identity)
            }
        }
        return .paragraph
    }

    /// Depth-cycled bullet matching the HTML `<li>` markers.
    private static func listBullet(depth: Int) -> String {
        let bullets = ["\u{2022}", "\u{25E6}", "\u{2023}"]
        return bullets[min(max(depth, 1) - 1, bullets.count - 1)]
    }

    /// Appends block runs, turning soft breaks into real newlines.
    private static func appendMarkdownRuns(
        _ runs: [MarkdownRun],
        from parsed: AttributedString,
        to combined: inout AttributedString
    ) {
        for run in runs {
            if run.inline?.contains(.softBreak) == true, run.link == nil {
                combined.append(AttributedString("\n"))
            } else {
                combined.append(AttributedString(parsed[run.range]))
            }
        }
    }
}

// MARK: - MatrixHTMLParser

/// Internal parser that converts Matrix HTML into `NSAttributedString`.
///
/// Uses a lightweight scanner to tokenize HTML into tags and text segments,
/// then maps the limited Matrix tag set directly to AppKit attributes. No
/// external dependencies — just Swift string processing and AppKit types.
private struct MatrixHTMLParser { // swiftlint:disable:this type_body_length

    private let html: String

    init(_ html: String) {
        self.html = html
    }

    // MARK: - Allowed Tags

    /// Tags we actively render. Everything else is stripped (text preserved).
    private static let allowedTags: Set<String> = [
        "b", "strong", "i", "em", "u", "s", "del", "code", "a", "span",
        "sub", "sup", "br", "font",
        "p", "div", "blockquote", "pre", "h1", "h2", "h3", "h4", "h5", "h6",
        "hr", "ul", "ol", "li",
        "table", "thead", "tbody", "tr", "th", "td", "caption"
    ]

    /// Tags that introduce block-level breaks.
    private static let blockTags: Set<String> = [
        "p", "div", "blockquote", "pre", "h1", "h2", "h3", "h4", "h5", "h6",
        "hr", "ul", "ol", "li",
        "table", "caption", "tr"
    ]

    /// Void (self-closing) tags that have no closing counterpart.
    private static let voidTags: Set<String> = ["br", "hr"]

    /// Tags whose content (including text children) should be suppressed entirely.
    private static let opaqueContentTags: Set<String> = [
        "script", "style", "title", "head"
    ]

    /// Allowed URL schemes for `<a href>` links (per spec).
    private static let allowedLinkSchemes: Set<String> = [
        "https", "http", "ftp", "mailto", "magnet", "matrix"
    ]

    // MARK: - Render State

    /// Per-element formatting state, pushed/popped as tags open/close.
    private struct Style {
        var bold = false
        var italic = false
        var isCode = false
        var isPreformatted = false
        var underline = false
        var strikethrough = false
        var baselineShift: Int = 0
        var foregroundColor: NSColor?
        var backgroundColor: NSColor?
        var linkURL: URL?
        var isSpoiler = false
    }

    // MARK: - Token Types

    /// A simple HTML token produced by the scanner.
    private enum Token {
        case text(String)
        case openTag(name: String, attributes: [String: String])
        case closeTag(name: String)
    }

    // MARK: - Parse Entry Point

    /// Parses the whole body into one attributed string. Code blocks and
    /// tables render inline (preformatted text, tab-delimited cells).
    func parse() -> NSAttributedString? {
        render(tokenize(removeMxReply(html)))
    }

    /// Parses the body into blocks, lifting top-level `<pre>` and `<table>`
    /// elements out of the surrounding prose. Nested ones (inside a list or
    /// blockquote) stay in the prose and render inline.
    func parseBlocks() -> [MessageBlock] {
        let tokens = tokenize(removeMxReply(html))
        var blocks: [MessageBlock] = []
        var pending: [Token] = []
        var openTags: [String] = []
        var index = 0

        func flush() {
            if let prose = render(pending) { blocks.append(.richText(prose)) }
            pending.removeAll()
        }

        while index < tokens.count {
            let token = tokens[index]

            if openTags.isEmpty, case .openTag(let name, _) = token, name == "pre" || name == "table" {
                let end = closingIndex(of: name, after: index, in: tokens[...])
                let inner = tokens[(index + 1)..<end]
                let block: MessageBlock? = name == "pre"
                    ? codeBlock(from: inner).map(MessageBlock.code)
                    : table(from: inner).map(MessageBlock.table)
                if let block {
                    flush()
                    blocks.append(block)
                    index = end + 1
                    continue
                }
            }

            switch token {
            case .openTag(let name, _) where !Self.voidTags.contains(name) && name != "img":
                openTags.append(name)
            case .closeTag(let name):
                if let open = openTags.lastIndex(of: name) { openTags.removeSubrange(open...) }
            default:
                break
            }

            // Whitespace between a lifted block and the next element would
            // otherwise lead the following prose.
            if pending.isEmpty, case .text(let text) = token,
               text.allSatisfy(\.isWhitespace) {
                index += 1
                continue
            }
            pending.append(token)
            index += 1
        }
        flush()
        return blocks
    }

    // MARK: - Block Extraction

    /// The index of the close tag matching the open tag at `start`, or
    /// `tokens.endIndex` when it is never closed.
    private func closingIndex(
        of name: String, after start: Int, in tokens: ArraySlice<Token>
    ) -> Int {
        var depth = 0
        for index in (start + 1)..<tokens.endIndex {
            switch tokens[index] {
            case .openTag(let open, _) where open == name:
                depth += 1
            case .closeTag(let close) where close == name:
                if depth == 0 { return index }
                depth -= 1
            default:
                break
            }
        }
        return tokens.endIndex
    }

    /// Builds a code block from the tokens inside a `<pre>`, or `nil` if it
    /// holds no text.
    private func codeBlock(from tokens: ArraySlice<Token>) -> MessageCodeBlock? {
        var code = ""
        var language: String?
        for token in tokens {
            switch token {
            case .text(let text):
                code += text
            case .openTag(let name, let attributes):
                if name == "br" {
                    code += "\n"
                } else if name == "code", language == nil {
                    language = attributes["class"]?
                        .split(separator: " ")
                        .first { $0.hasPrefix("language-") }
                        .map { String($0.dropFirst("language-".count)) }
                }
            case .closeTag:
                break
            }
        }
        // A trailing newline is the `<pre>` convention, not a blank last line.
        if code.hasSuffix("\n") { code.removeLast() }
        return code.isEmpty ? nil : MessageCodeBlock(code: code, language: language)
    }

    /// Builds a table from the tokens inside a `<table>`, or `nil` if it has
    /// no rows.
    private func table(from tokens: ArraySlice<Token>) -> MessageTable? {
        var caption: NSAttributedString?
        var rows: [MessageTable.Row] = []
        var cells: [(cell: MessageTable.Cell, isHeader: Bool)] = []
        var inHead = false

        func finishRow() {
            guard !cells.isEmpty else { return }
            rows.append(MessageTable.Row(
                cells: cells.map(\.cell),
                isHeader: inHead || cells.allSatisfy(\.isHeader)
            ))
            cells.removeAll()
        }

        var index = tokens.startIndex
        while index < tokens.endIndex {
            switch tokens[index] {
            case .openTag(let name, let attributes):
                switch name {
                case "thead":
                    finishRow()
                    inHead = true
                case "tbody":
                    finishRow()
                    inHead = false
                case "tr":
                    finishRow()
                case "caption", "th", "td":
                    // The matching close tag is included so the cell renders
                    // with its own `<th>`/`<caption>` styling.
                    let end = closingIndex(of: name, after: index, in: tokens)
                    let last = min(end, tokens.endIndex - 1)
                    let content = render(Array(tokens[index...last])) ?? NSAttributedString()
                    if name == "caption" {
                        caption = content
                    } else {
                        cells.append((
                            MessageTable.Cell(content: content, alignment: alignment(of: attributes)),
                            name == "th"
                        ))
                    }
                    index = last
                default:
                    break
                }
            case .closeTag(let name):
                if name == "tr" { finishRow() }
                if name == "thead" { finishRow(); inHead = false }
            case .text:
                break
            }
            index += 1
        }
        finishRow()
        return rows.isEmpty ? nil : MessageTable(caption: caption, rows: rows)
    }

    private func alignment(of attributes: [String: String]) -> MessageTable.Alignment {
        let style = (attributes["style"] ?? "").lowercased().replacing(" ", with: "")
        let align = attributes["align"]?.lowercased()
        if align == "center" || style.contains("text-align:center") { return .center }
        if align == "right" || style.contains("text-align:right") { return .trailing }
        return .leading
    }

    // MARK: - Inline Rendering

    /// Renders a token run into an attributed string, or `nil` if it has no
    /// visible content.
    private func render(_ tokens: [Token]) -> NSAttributedString? {
        let result = NSMutableAttributedString()
        var styleStack: [Style] = [Style()]
        var blockquoteDepth = 0
        var listStack: [(ordered: Bool, counter: Int)] = []
        var suppressNextBlockBreak = false
        /// Nesting depth inside tags whose content should be suppressed (e.g. `<script>`).
        var opaqueDepth = 0
        /// Whether the first `<td>`/`<th>` in the current `<tr>` has been emitted.
        var isFirstCellInRow = true

        // Deferred block-element post-processing (headings, blockquotes, pre, list items).
        struct DeferredBlock {
            let tag: String
            let startIndex: Int
            var attributes: [String: String] = [:]
        }
        var deferredStack: [DeferredBlock] = []

        for token in tokens {
            switch token {
            case .text(let text):
                // Suppress text inside opaque-content tags like <script>.
                guard opaqueDepth == 0 else { continue }

                let current = styleStack.last!
                let processed: String
                if current.isPreformatted {
                    processed = text
                } else {
                    // Collapse whitespace in non-preformatted context.
                    let collapsed = collapseWhitespace(text)
                    // Suppress whitespace-only text between block elements.
                    if collapsed.unicodeScalars.allSatisfy(\.properties.isWhitespace)
                        && result.length > 0 {
                        let lastChar = result.attributedSubstring(
                            from: NSRange(location: result.length - 1, length: 1)
                        ).string
                        if lastChar == "\n" { continue }
                    }
                    processed = collapsed
                }
                guard !processed.isEmpty else { continue }
                let attrs = buildAttributes(from: current)
                result.append(NSAttributedString(string: processed, attributes: attrs))

            case .openTag(let name, let attributes):
                let tag = name.lowercased()

                // Track nesting into opaque-content tags.
                if Self.opaqueContentTags.contains(tag) {
                    opaqueDepth += 1
                    continue
                }
                guard opaqueDepth == 0 else { continue }

                // Images are only ever custom emoticons; an `img` is void, so
                // it never pushes a style.
                if tag == "img" {
                    if let emoticon = emoticon(from: attributes, style: styleStack.last!) {
                        result.append(emoticon)
                    }
                    continue
                }

                guard Self.allowedTags.contains(tag) else { continue }

                // Pre-element block break.
                if Self.blockTags.contains(tag) {
                    if suppressNextBlockBreak {
                        suppressNextBlockBreak = false
                    } else {
                        ensureBlockBreak(in: result)
                    }
                }

                // Push a copy of the current style.
                var style = styleStack.last!

                switch tag {
                case "b", "strong":
                    style.bold = true
                case "i", "em":
                    style.italic = true
                case "u":
                    style.underline = true
                case "s", "del":
                    style.strikethrough = true
                case "code":
                    style.isCode = true
                case "sub":
                    style.baselineShift -= 1
                case "sup":
                    style.baselineShift += 1
                case "br":
                    let attrs = buildAttributes(from: style)
                    result.append(NSAttributedString(string: "\n", attributes: attrs))
                case "a":
                    if let href = attributes["href"], !href.isEmpty,
                       let url = URL(string: href),
                       let scheme = url.scheme?.lowercased(),
                       Self.allowedLinkSchemes.contains(scheme) {
                        style.linkURL = url
                    }
                case "span":
                    if let colorHex = attributes["data-mx-color"], !colorHex.isEmpty {
                        style.foregroundColor = NSColor(matrixHex: colorHex)
                    }
                    if let bgHex = attributes["data-mx-bg-color"], !bgHex.isEmpty {
                        style.backgroundColor = NSColor(matrixHex: bgHex)
                    }
                    if attributes.keys.contains("data-mx-spoiler") {
                        style.isSpoiler = true
                    }
                case "font":
                    if let colorHex = attributes["data-mx-color"], !colorHex.isEmpty {
                        style.foregroundColor = NSColor(matrixHex: colorHex)
                    } else if let colorHex = attributes["color"], !colorHex.isEmpty {
                        style.foregroundColor = NSColor(matrixHex: colorHex)
                    }
                    if let bgHex = attributes["data-mx-bg-color"], !bgHex.isEmpty {
                        style.backgroundColor = NSColor(matrixHex: bgHex)
                    }

                case "p", "div":
                    deferredStack.append(DeferredBlock(tag: tag, startIndex: result.length))

                case "blockquote":
                    blockquoteDepth += 1
                    let baseFont = MessageTextScale.baseFont
                            let indent = QuoteTextAttachment.indentWidth(for: baseFont)
                    let paraStyle = NSMutableParagraphStyle()
                    paraStyle.firstLineHeadIndent = 0
                    paraStyle.headIndent = indent
                    paraStyle.tailIndent = -indent
                    let markerAttrs: [NSAttributedString.Key: Any] = [
                        .font: baseFont,
                        .blockquoteMarker: true,
                        .paragraphStyle: paraStyle
                    ]
                    result.append(NSAttributedString(
                        string: "\u{FFFC}", attributes: markerAttrs
                    ))
                    result.append(NSAttributedString(
                        string: " ", attributes: [.font: baseFont, .paragraphStyle: paraStyle]
                    ))
                    suppressNextBlockBreak = true
                    deferredStack.append(DeferredBlock(
                        tag: tag, startIndex: result.length
                    ))

                case "pre":
                    style.isPreformatted = true
                    style.isCode = true
                    deferredStack.append(DeferredBlock(tag: tag, startIndex: result.length))

                case "h1", "h2", "h3", "h4", "h5", "h6":
                    style.bold = true
                    deferredStack.append(DeferredBlock(tag: tag, startIndex: result.length))

                case "hr":
                    let separator = NSAttributedString(
                        string: "\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}",
                        attributes: [
                            .font: MessageTextScale.baseFont,
                            .foregroundColor: NSColor.separatorColor
                        ]
                    )
                    result.append(separator)

                case "ul":
                    listStack.append((ordered: false, counter: 0))
                case "ol":
                    let startValue = attributes["start"].flatMap(Int.init) ?? 1
                    listStack.append((ordered: true, counter: startValue - 1))

                case "li":
                    if !listStack.isEmpty {
                        let depth = listStack.count
                        let lastIndex = listStack.count - 1
                        let marker: String
                        if listStack[lastIndex].ordered {
                            listStack[lastIndex].counter += 1
                            marker = "\(listStack[lastIndex].counter). "
                        } else {
                            let bullets = ["\u{2022}", "\u{25E6}", "\u{2023}"]
                            marker = "\(bullets[min(depth - 1, bullets.count - 1)]) "
                        }
                        ensureNewline(in: result)
                        let baseFont = MessageTextScale.baseFont
                        let markerWidth = (marker as NSString)
                            .size(withAttributes: [.font: baseFont]).width
                        let basePad: CGFloat = 6.0
                        let leadingPad: CGFloat = basePad + CGFloat(depth - 1) * 12.0
                        let contentIndent = leadingPad + markerWidth
                        let paraStyle = NSMutableParagraphStyle()
                        paraStyle.firstLineHeadIndent = leadingPad
                        paraStyle.headIndent = contentIndent
                        let markerAttrs: [NSAttributedString.Key: Any] = [
                            .font: baseFont,
                            .paragraphStyle: paraStyle
                        ]
                        result.append(NSAttributedString(string: marker, attributes: markerAttrs))
                        deferredStack.append(DeferredBlock(tag: tag, startIndex: result.length))
                    }

                // MARK: Table elements (tab-delimited fallback rendering)
                case "table", "thead", "tbody":
                    if tag == "table" {
                        isFirstCellInRow = true
                    }
                case "tr":
                    isFirstCellInRow = true
                case "caption":
                    style.bold = true
                case "th":
                    style.bold = true
                    if !isFirstCellInRow {
                        let attrs = buildAttributes(from: styleStack.last!)
                        result.append(NSAttributedString(string: "\t", attributes: attrs))
                    }
                    isFirstCellInRow = false
                case "td":
                    if !isFirstCellInRow {
                        let attrs = buildAttributes(from: styleStack.last!)
                        result.append(NSAttributedString(string: "\t", attributes: attrs))
                    }
                    isFirstCellInRow = false

                default:
                    break
                }

                // Push style for non-void tags.
                if !Self.voidTags.contains(tag) {
                    styleStack.append(style)
                }

            case .closeTag(let name):
                let tag = name.lowercased()

                // Track leaving opaque-content tags.
                if Self.opaqueContentTags.contains(tag) {
                    opaqueDepth = max(0, opaqueDepth - 1)
                    continue
                }
                guard opaqueDepth == 0 else { continue }

                guard Self.allowedTags.contains(tag), !Self.voidTags.contains(tag) else {
                    continue
                }

                switch tag {
                case "p", "div":
                    if let deferred = deferredStack.last, deferred.tag == tag {
                        deferredStack.removeLast()
                        let contentRange = NSRange(
                            location: deferred.startIndex,
                            length: result.length - deferred.startIndex
                        )
                        // Apply paragraph spacing only to top-level paragraphs.
                        // Inside blockquotes, the blockquote's own style handles spacing.
                        if contentRange.length > 0 && blockquoteDepth == 0 {
                            let style = NSMutableParagraphStyle()
                            style.paragraphSpacingBefore = 6
                            result.addAttribute(
                                .paragraphStyle, value: style, range: contentRange
                            )
                        }
                    }
                    ensureBlockBreak(in: result)

                case "blockquote":
                    if let deferred = deferredStack.last, deferred.tag == "blockquote" {
                        deferredStack.removeLast()
                        let contentRange = NSRange(
                            location: deferred.startIndex,
                            length: result.length - deferred.startIndex
                        )
                        if contentRange.length > 0 {
                            // Apply paragraph style for blockquote wrapping.
                            let baseFont = MessageTextScale.baseFont
                    let indent = QuoteTextAttachment.indentWidth(for: baseFont)
                            let style = NSMutableParagraphStyle()
                            style.firstLineHeadIndent = 0
                            style.headIndent = indent
                            style.tailIndent = -indent
                            style.paragraphSpacingBefore = 6
                            result.addAttribute(
                                .paragraphStyle, value: style, range: contentRange
                            )
                        }
                    }
                    blockquoteDepth -= 1
                    ensureBlockBreak(in: result)

                case "pre":
                    if let deferred = deferredStack.last, deferred.tag == "pre" {
                        deferredStack.removeLast()
                        let range = NSRange(
                            location: deferred.startIndex,
                            length: result.length - deferred.startIndex
                        )
                        if range.length > 0 {
                            result.addAttribute(
                                .backgroundColor,
                                value: NSColor.gray.withAlphaComponent(0.12),
                                range: range
                            )
                            let style = NSMutableParagraphStyle()
                            style.paragraphSpacingBefore = 6
                            style.paragraphSpacing = 6
                            result.addAttribute(.paragraphStyle, value: style, range: range)
                        }
                    }
                    ensureBlockBreak(in: result)

                case "h1", "h2", "h3", "h4", "h5", "h6":
                    if let deferred = deferredStack.last, deferred.tag == tag {
                        deferredStack.removeLast()
                        let range = NSRange(
                            location: deferred.startIndex,
                            length: result.length - deferred.startIndex
                        )
                        if range.length > 0 {
                            let level = Int(String(tag.last!))!
                            let scales: [CGFloat] = [1.5, 1.35, 1.2, 1.1, 1.05, 1.0]
                            let scale = scales[min(level - 1, scales.count - 1)]
                            let headingSize = MessageTextScale.baseFontSize * scale
                            let headingFont = NSFont.boldSystemFont(ofSize: headingSize)
                            result.addAttribute(.font, value: headingFont, range: range)
                            let style = NSMutableParagraphStyle()
                            style.paragraphSpacingBefore = 6
                            style.paragraphSpacing = 2
                            result.addAttribute(.paragraphStyle, value: style, range: range)
                        }
                    }
                    ensureBlockBreak(in: result)

                case "ul", "ol":
                    if !listStack.isEmpty {
                        listStack.removeLast()
                    }
                    ensureBlockBreak(in: result)

                case "li":
                    if let deferred = deferredStack.last, deferred.tag == "li" {
                        deferredStack.removeLast()
                        let contentRange = NSRange(
                            location: deferred.startIndex,
                            length: result.length - deferred.startIndex
                        )
                        if contentRange.length > 0 {
                            // Re-derive the paragraph style for this list depth.
                            let depth = listStack.count
                            if depth > 0 {
                                let baseFont = MessageTextScale.baseFont
                                // Use a placeholder marker to measure width consistently.
                                let sampleMarker = listStack[depth - 1].ordered ? "0. " : "\u{2022} "
                                let markerWidth = (sampleMarker as NSString)
                                    .size(withAttributes: [.font: baseFont]).width
                                let basePad: CGFloat = 6.0
                                let leadingPad = basePad + CGFloat(depth - 1) * 12.0
                                let contentIndent = leadingPad + markerWidth
                                let style = NSMutableParagraphStyle()
                                style.firstLineHeadIndent = leadingPad
                                style.headIndent = contentIndent
                                result.addAttribute(
                                    .paragraphStyle, value: style, range: contentRange
                                )
                            }
                        }
                    }

                case "table":
                    ensureBlockBreak(in: result)
                case "caption", "tr":
                    ensureBlockBreak(in: result)
                case "thead", "tbody", "th", "td":
                    break

                default:
                    break
                }

                // Pop style.
                if styleStack.count > 1 {
                    styleStack.removeLast()
                }
            }
        }

        // Trim trailing newlines.
        while result.length > 0 {
            let last = result.attributedSubstring(
                from: NSRange(location: result.length - 1, length: 1)
            ).string
            if last == "\n" {
                result.deleteCharacters(in: NSRange(location: result.length - 1, length: 1))
            } else {
                break
            }
        }

        if result.length == 0 { return nil }

        // Detect bare Matrix identifiers that are not wrapped in <a> tags,
        // before URL detection (see resolveMarkdown step 3): NSDataDetector
        // mistakes the server portion for a bare URL and would fragment the
        // identifier. linkBareURLs skips ranges claimed here.
        MatrixIdentifierLinker.linkify(result)
        linkBareURLs(in: result)

        return result
    }

    // MARK: - Attribute Builder

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    /// An inline emoticon for an `<img data-mx-emoticon>` element, or nil when
    /// the element is not one. The spec treats an `img` as an emoticon if and
    /// only if the attribute is present, whatever its value, and forbids loading
    /// images from anything but an `mxc://` URI.
    private func emoticon(
        from attributes: [String: String], style: Style
    ) -> NSAttributedString? {
        guard attributes.keys.contains("data-mx-emoticon"),
            let source = attributes["src"], (try? MXCURI(source))?.components != nil
        else { return nil }
        let textAttributes = buildAttributes(from: style)
        let font = textAttributes[.font] as? NSFont
            ?? NSFont.systemFont(ofSize: MessageTextScale.baseFontSize)
        let attachment = EmoticonTextAttachment(
            mxcURI: source, altText: attributes["alt"], shortcode: attributes["title"], font: font)
        let result = NSMutableAttributedString(attachment: attachment)
        let range = NSRange(location: 0, length: result.length)
        result.addAttributes(textAttributes, range: range)
        if let shortcode = attributes["title"], !shortcode.isEmpty {
            result.addAttribute(.toolTip, value: shortcode, range: range)
        }
        return result
    }

    private func buildAttributes(from style: Style) -> [NSAttributedString.Key: Any] {
        let baseSize = MessageTextScale.baseFontSize
        var attrs: [NSAttributedString.Key: Any] = [:]

        // Font
        let font: NSFont
        if style.isCode || style.isPreformatted {
            let weight: NSFont.Weight = style.bold ? .bold : .regular
            font = NSFont.monospacedSystemFont(ofSize: baseSize, weight: weight)
        } else {
            var traits: NSFontDescriptor.SymbolicTraits = []
            if style.bold { traits.insert(.bold) }
            if style.italic { traits.insert(.italic) }
            if traits.isEmpty {
                font = NSFont.systemFont(ofSize: baseSize)
            } else {
                let desc = NSFont.systemFont(ofSize: baseSize)
                    .fontDescriptor.withSymbolicTraits(traits)
                font = NSFont(descriptor: desc, size: baseSize)
                    ?? NSFont.systemFont(ofSize: baseSize)
            }
        }

        // Apply size scaling for sub/sup.
        if style.baselineShift != 0 {
            let scaledSize = baseSize * 0.75
            let scaledFont: NSFont
            if style.isCode {
                scaledFont = NSFont.monospacedSystemFont(
                    ofSize: scaledSize, weight: style.bold ? .bold : .regular
                )
            } else {
                var traits: NSFontDescriptor.SymbolicTraits = []
                if style.bold { traits.insert(.bold) }
                if style.italic { traits.insert(.italic) }
                let desc = NSFont.systemFont(ofSize: scaledSize)
                    .fontDescriptor.withSymbolicTraits(traits)
                scaledFont = NSFont(descriptor: desc, size: scaledSize)
                    ?? NSFont.systemFont(ofSize: scaledSize)
            }
            attrs[.font] = scaledFont
            let offset = style.baselineShift > 0
                ? baseSize * 0.35
                : -(baseSize * 0.15)
            attrs[.baselineOffset] = offset
        } else {
            attrs[.font] = font
        }

        // Decorations
        if style.underline {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        if style.strikethrough {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }

        // Colors
        if let fg = style.foregroundColor {
            attrs[.foregroundColor] = fg
        }
        if style.isCode && !style.isPreformatted {
            attrs[.backgroundColor] = NSColor.gray.withAlphaComponent(0.12)
        }
        if let bg = style.backgroundColor {
            attrs[.backgroundColor] = bg
        }

        // Spoiler
        if style.isSpoiler {
            attrs[.foregroundColor] = NSColor.labelColor.withAlphaComponent(0.0)
            attrs[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.8)
            attrs[.matrixSpoiler] = true
        }

        // Link
        if let url = style.linkURL {
            attrs[.link] = url
        }

        return attrs
    }

    // MARK: - HTML Tokenizer

    /// Tokenizes HTML into a sequence of text, open-tag, and close-tag tokens.
    /// Handles entity decoding, attribute parsing, and self-closing tags.
    ///
    /// Scans using the string's `unicodeScalars` view so that combining marks
    /// (e.g. U+0E4B) following `<` or `>` are not merged into a single
    /// grapheme cluster with the delimiter, which would cause `Character`-level
    /// comparisons like `firstIndex(of: ">")` to fail.
    private func tokenize(_ html: String) -> [Token] {
        var tokens: [Token] = []
        let scalars = html.unicodeScalars
        var index = scalars.startIndex

        while index < scalars.endIndex {
            if scalars[index] == "<" {
                // Try to parse a tag.
                let afterLT = scalars.index(after: index)
                if let tagEnd = scalars[afterLT...].firstIndex(of: ">") {
                    let tagContent = String(scalars[afterLT..<tagEnd])
                    let tagString = tagContent.trimmingCharacters(in: .whitespaces)

                    if tagString.hasPrefix("!--") {
                        // HTML comment — skip entirely.
                        if let commentEnd = String(scalars[index...]).range(of: "-->") {
                            let offset = String(scalars[index...]).distance(
                                from: String(scalars[index...]).startIndex,
                                to: commentEnd.upperBound
                            )
                            index = scalars.index(index, offsetBy: offset)
                        } else {
                            index = scalars.endIndex
                        }
                        continue
                    } else if tagString.hasPrefix("!") || tagString.hasPrefix("?") {
                        // Doctype or processing instruction — skip.
                        index = scalars.index(after: tagEnd)
                        continue
                    } else if tagString.hasPrefix("/") {
                        // Close tag.
                        let name = String(tagString.dropFirst())
                            .trimmingCharacters(in: .whitespaces)
                            .lowercased()
                            .split(separator: " ").first
                            .map(String.init) ?? ""
                        if !name.isEmpty {
                            tokens.append(.closeTag(name: name))
                        }
                    } else {
                        // Open tag (possibly self-closing).
                        let (name, attributes) = parseTagContent(tagString)
                        let lowerName = name.lowercased()
                        tokens.append(.openTag(name: lowerName, attributes: attributes))
                        // If self-closing or a void element, auto-close.
                        if tagString.hasSuffix("/") || Self.voidTags.contains(lowerName) {
                            // Void tags don't get a close token — handled by not pushing style.
                        }
                    }
                    index = scalars.index(after: tagEnd)
                } else {
                    // Malformed: < without matching >. Treat as text.
                    tokens.append(.text(String(scalars[index])))
                    index = scalars.index(after: index)
                }
            } else {
                // Accumulate text until the next tag.
                var textEnd = index
                while textEnd < scalars.endIndex && scalars[textEnd] != "<" {
                    textEnd = scalars.index(after: textEnd)
                }
                let rawText = String(scalars[index..<textEnd])
                let decoded = decodeHTMLEntities(rawText)
                tokens.append(.text(decoded))
                index = textEnd
            }
        }

        return tokens
    }

    /// Parses the content inside `< ... >` into a tag name and attribute dictionary.
    private func parseTagContent(_ content: String) -> (name: String, attributes: [String: String]) {
        // Remove trailing / for self-closing tags.
        var cleaned = content
        if cleaned.hasSuffix("/") {
            cleaned = String(cleaned.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Split into parts: first is the tag name, rest are attributes.
        var index = cleaned.startIndex
        // Find end of tag name.
        while index < cleaned.endIndex && !cleaned[index].isWhitespace {
            index = cleaned.index(after: index)
        }
        let name = String(cleaned[cleaned.startIndex..<index])

        // Parse attributes.
        var attributes: [String: String] = [:]
        var remaining = cleaned[index...].trimmingCharacters(in: .whitespacesAndNewlines)

        while !remaining.isEmpty {
            // An attribute name runs to whitespace or `=`.
            let nameEnd = remaining.firstIndex(where: { $0.isWhitespace || $0 == "=" })
                ?? remaining.endIndex
            let attrName = remaining[remaining.startIndex..<nameEnd].lowercased()
            let afterName = remaining[nameEnd...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard afterName.hasPrefix("=") else {
                // Bare attribute (e.g. `data-mx-spoiler` or `data-mx-emoticon`),
                // which may be followed by further attributes.
                if !attrName.isEmpty {
                    attributes[attrName] = ""
                }
                remaining = afterName
                continue
            }
            var afterEq = String(afterName.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)

            let value: String
            if afterEq.hasPrefix("\"") {
                afterEq = String(afterEq.dropFirst())
                if let closeQuote = afterEq.firstIndex(of: "\"") {
                    value = String(afterEq[afterEq.startIndex..<closeQuote])
                    remaining = String(
                        afterEq[afterEq.index(after: closeQuote)...]
                    ).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    value = afterEq
                    remaining = ""
                }
            } else if afterEq.hasPrefix("'") {
                afterEq = String(afterEq.dropFirst())
                if let closeQuote = afterEq.firstIndex(of: "'") {
                    value = String(afterEq[afterEq.startIndex..<closeQuote])
                    remaining = String(
                        afterEq[afterEq.index(after: closeQuote)...]
                    ).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    value = afterEq
                    remaining = ""
                }
            } else {
                // Unquoted value — read until whitespace.
                if let spaceIndex = afterEq.firstIndex(where: \.isWhitespace) {
                    value = String(afterEq[afterEq.startIndex..<spaceIndex])
                    remaining = String(
                        afterEq[spaceIndex...]
                    ).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    value = afterEq
                    remaining = ""
                }
            }

            if !attrName.isEmpty {
                attributes[attrName] = decodeHTMLEntities(value)
            }
        }

        return (name, attributes)
    }

    // MARK: - Preprocessing

    /// Removes `<mx-reply>...</mx-reply>` blocks from the HTML string.
    private func removeMxReply(_ html: String) -> String {
        guard let openRange = html.range(
            of: "<mx-reply>", options: .caseInsensitive
        ) else { return html }

        if let closeRange = html.range(
            of: "</mx-reply>", options: .caseInsensitive,
            range: openRange.upperBound..<html.endIndex
        ) {
            var result = html
            result.removeSubrange(openRange.lowerBound..<closeRange.upperBound)
            return result
        }
        // Unclosed mx-reply — remove from open tag to end.
        var result = html
        result.removeSubrange(openRange.lowerBound..<html.endIndex)
        return result
    }

    // MARK: - HTML Entity Decoding

    /// Decodes common HTML entities and numeric character references.
    private func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }

        var result = text
        // Named entities (common subset).
        result = result.replacing("&amp;", with: "&")
        result = result.replacing("&lt;", with: "<")
        result = result.replacing("&gt;", with: ">")
        result = result.replacing("&quot;", with: "\"")
        result = result.replacing("&apos;", with: "'")
        result = result.replacing("&nbsp;", with: "\u{00A0}")

        // Numeric character references: &#123; or &#x1F4A9;
        result = decodeNumericEntities(result)

        return result
    }

    /// Decodes `&#NNN;` and `&#xHHH;` numeric character references.
    private func decodeNumericEntities(_ text: String) -> String {
        guard text.contains("&#") else { return text }
        var result = ""
        var index = text.startIndex

        while index < text.endIndex {
            if text[index] == "&",
               text.index(after: index) < text.endIndex,
               text[text.index(after: index)] == "#" {
                // Try to parse numeric entity.
                let entityStart = index
                index = text.index(index, offsetBy: 2)
                let isHex = index < text.endIndex && (text[index] == "x" || text[index] == "X")
                if isHex { index = text.index(after: index) }

                var digits = ""
                while index < text.endIndex && text[index] != ";" {
                    digits.append(text[index])
                    index = text.index(after: index)
                }
                if index < text.endIndex && text[index] == ";" {
                    index = text.index(after: index) // skip ;
                    let codePoint = isHex
                        ? UInt32(digits, radix: 16)
                        : UInt32(digits, radix: 10)
                    if let cp = codePoint, let scalar = Unicode.Scalar(cp) {
                        result.append(Character(scalar))
                        continue
                    }
                }
                // Failed to parse — output as-is.
                result.append(contentsOf: text[entityStart..<index])
            } else {
                result.append(text[index])
                index = text.index(after: index)
            }
        }
        return result
    }

    // MARK: - Whitespace Helpers

    /// Collapses runs of whitespace into single spaces (HTML whitespace normalization).
    ///
    /// Operates on unicode scalars rather than grapheme clusters so that
    /// combining marks (e.g. U+0E4B Thai Mai Chattawa) following a space
    /// are preserved. Swift groups a space + combining mark into a single
    /// `Character` whose `.isWhitespace` returns `true`, which would
    /// silently discard the combining mark.
    private func collapseWhitespace(_ text: String) -> String {
        var result = ""
        var lastWasSpace = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace || scalar == "\n" {
                if !lastWasSpace {
                    result.append(" ")
                    lastWasSpace = true
                }
            } else {
                result.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
        }
        return result
    }

    /// Ensures the result ends with a newline before a new block element.
    private func ensureBlockBreak(in result: NSMutableAttributedString) {
        guard result.length > 0 else { return }
        let lastChar = result.attributedSubstring(
            from: NSRange(location: result.length - 1, length: 1)
        ).string
        if lastChar != "\n" {
            result.append(NSAttributedString(string: "\n"))
        }
    }

    /// Ensures the result ends with a newline (single).
    private func ensureNewline(in result: NSMutableAttributedString) {
        guard result.length > 0 else { return }
        let lastChar = result.attributedSubstring(
            from: NSRange(location: result.length - 1, length: 1)
        ).string
        if lastChar != "\n" {
            result.append(NSAttributedString(string: "\n"))
        }
    }

    /// Detects bare URLs in the attributed string that are not already
    /// covered by an `<a>` tag or a Matrix identifier link and adds a
    /// `.link` attribute for them.
    ///
    /// This is needed because `isAutomaticLinkDetectionEnabled` is disabled
    /// on the text view, so any URL not wrapped in an `<a>` tag would be
    /// rendered as unclickable plain text.
    private func linkBareURLs(in result: NSMutableAttributedString) {
        let plainString = result.string
        guard let detector = try? NSDataDetector(
            types: NSTextCheckingResult.CheckingType.link.rawValue
        ) else { return }

        let matches = detector.matches(
            in: plainString,
            range: NSRange(location: 0, length: result.length)
        )

        for match in matches {
            // Skip ranges that already have a .link attribute (from <a> tags
            // or MatrixIdentifierLinker).
            if MatrixIdentifierLinker.hasLink(in: result, range: match.range) { continue }

            if let url = match.url {
                result.addAttribute(.link, value: url, range: match.range)
            }
        }
    }
}

// MARK: - NSColor Hex Initializer

extension NSColor {
    /// Creates a color from a Matrix hex color string (e.g. `"#ff0000"` or `"ff0000"`).
    convenience init?(matrixHex hex: String) {
        var cleaned = hex.trimmingCharacters(in: .whitespaces)
        if cleaned.hasPrefix("#") {
            cleaned = String(cleaned.dropFirst())
        }
        guard cleaned.count == 6,
              let value = UInt64(cleaned, radix: 16)
        else { return nil }

        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        self.init(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}
