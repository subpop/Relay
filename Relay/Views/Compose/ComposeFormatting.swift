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

enum ComposeMode: String, CaseIterable, Identifiable {
    case richText
    case markdown
    case plainText

    static let defaultKey = "behavior.defaultComposeMode"

    static func preferredDefault(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: defaultKey).flatMap(Self.init(rawValue:)) ?? .richText
    }

    var id: String { rawValue }

    var label: String {
        switch self {
        case .richText: "Rich Text"
        case .markdown: "Markdown"
        case .plainText: "Plain Text"
        }
    }
}

enum ComposeFormat: Hashable {
    case bold, italic, underline, strikethrough, link
}

/// Converts the editor's supported attributes into Matrix's restricted HTML.
/// AppKit's generic HTML writer includes unsupported markup and must not be used here.
enum ComposeFormatting {
    static func activeFormats(
        in attributed: NSAttributedString, selection: NSRange,
        typingAttributes: [NSAttributedString.Key: Any]
    ) -> Set<ComposeFormat> {
        if selection.length == 0 {
            return formats(in: typingAttributes)
        }
        guard NSMaxRange(selection) <= attributed.length else { return [] }
        var active: Set<ComposeFormat> = [.bold, .italic, .underline, .strikethrough, .link]
        attributed.enumerateAttributes(in: selection) { attributes, _, _ in
            active.formIntersection(formats(in: attributes))
        }
        return active
    }

    private static func formats(in attributes: [NSAttributedString.Key: Any]) -> Set<ComposeFormat> {
        var result: Set<ComposeFormat> = []
        let traits = (attributes[.font] as? NSFont)?.fontDescriptor.symbolicTraits ?? []
        if traits.contains(.bold) { result.insert(.bold) }
        if traits.contains(.italic) { result.insert(.italic) }
        if (attributes[.underlineStyle] as? Int ?? 0) != 0 { result.insert(.underline) }
        if (attributes[.strikethroughStyle] as? Int ?? 0) != 0 { result.insert(.strikethrough) }
        if attributes[.link] != nil { result.insert(.link) }
        return result
    }

    static func draftText(from attributed: NSAttributedString) -> String {
        var result = ""
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attrs, range, _ in
            result += (attrs[.attachment] as? PillTextAttachment)?.userId
                ?? (attributed.string as NSString).substring(with: range)
        }
        return result
    }

    static func plainText(from attributed: NSAttributedString) -> String {
        var result = ""
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attrs, range, _ in
            result += (attrs[.attachment] as? PillTextAttachment)?.displayName
                ?? (attributed.string as NSString).substring(with: range)
        }
        return result
    }

    static func html(from attributed: NSAttributedString) -> String {
        var result = ""
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attrs, range, _ in
            let attachment = attrs[.attachment] as? PillTextAttachment
            let visible = attachment?.displayName ?? (attributed.string as NSString).substring(with: range)
            let font = attrs[.font] as? NSFont
            let traits = font?.fontDescriptor.symbolicTraits ?? []
            let bold = traits.contains(.bold)
            let italic = traits.contains(.italic)
            let underline = (attrs[.underlineStyle] as? Int ?? 0) != 0
            let strike = (attrs[.strikethroughStyle] as? Int ?? 0) != 0
            let target = (attrs[.mentionTargetID] as? String).map { "https://matrix.to/#/\($0)" }
                ?? (attrs[.link] as? URL)?.absoluteString
            if let target { result += "<a href=\"\(escape(target))\">" }
            if bold { result += "<strong>" }
            if italic { result += "<em>" }
            if underline { result += "<u>" }
            if strike { result += "<del>" }
            result += escape(visible).replacing("\n", with: "<br>")
            if strike { result += "</del>" }
            if underline { result += "</u>" }
            if italic { result += "</em>" }
            if bold { result += "</strong>" }
            if target != nil { result += "</a>" }
        }
        return result
    }

    static func markdown(from attributed: NSAttributedString) -> String {
        var result = ""
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attrs, range, _ in
            let attachment = attrs[.attachment] as? PillTextAttachment
            let visible = attachment?.displayName ?? (attributed.string as NSString).substring(with: range)
            let font = attrs[.font] as? NSFont
            let traits = font?.fontDescriptor.symbolicTraits ?? []
            var source = visible.replacing("\\", with: "\\\\")
                .replacing("*", with: "\\*")
                .replacing("_", with: "\\_")
                .replacing("[", with: "\\[")
                .replacing("]", with: "\\]")
                .replacing("<", with: "\\<")
                .replacing(">", with: "\\>")
            if traits.contains(.bold) { source = "**\(source)**" }
            if traits.contains(.italic) { source = "*\(source)*" }
            if (attrs[.strikethroughStyle] as? Int ?? 0) != 0 { source = "~~\(source)~~" }
            if let id = attrs[.mentionTargetID] as? String {
                source = "[\(source)](https://matrix.to/#/\(id))"
            } else if let url = attrs[.link] as? URL {
                source = "[\(source)](\(url.absoluteString))"
            }
            result += source
        }
        return result
    }

    private static func escape(_ value: String) -> String {
        value.replacing("&", with: "&amp;")
            .replacing("<", with: "&lt;")
            .replacing(">", with: "&gt;")
            .replacing("\"", with: "&quot;")
    }
}
