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
import Testing

@testable import Relay

// MARK: - Timeline Height / Clipping Measurement Tests
//
// These are headless regression guards for timeline message clipping — the
// class of bug where a message row is allotted slightly less height than its
// content actually draws, so the bottom/top gets cut off. They need no
// homeserver: they reconstruct the exact TextKit layout `MessageTextContent`
// uses and assert the content fits within the height the timeline measures.
//
// They cover three independent clipping causes:
//   1. Fractional container-width wrapping (MessageTextView.sizeThatFits).
//   2. Mention-pill line growth and vertical padding (PillTextAttachment.paddedBounds).
//   3. Link-preview card height determinism (LinkPreviewView + aspect cache).

@MainActor
struct TimelineHeightMeasurementTests {

    init() {
        // Several tests parse through MatrixHTMLParser/MessageTextScale.
        // This test target shares UserDefaults with the app (bundle_loader),
        // so a real, persisted text-zoom level from manual testing could
        // otherwise leak into a comparison here. Reset for hermeticity.
        UserDefaults.standard.removeObject(forKey: MessageTextScale.userDefaultsKey)
    }

    // MARK: - TextKit Layout Harness

    /// A faithful replica of the TextKit 2 stack that `MessageTextView.makeNSView`
    /// builds, so height/geometry measured here matches what the app renders.
    private struct Layout {
        let tlm: NSTextLayoutManager
        let container: NSTextContainer
        let contentStorage: NSTextContentStorage
        /// The ceil'd usage-bounds height — what `MessageTextView.sizeThatFits`
        /// reports and the timeline uses as the row's text height.
        let usedHeight: CGFloat
    }

    /// Lays out `attributed` at the given container width using the app's exact
    /// TextKit 2 settings (`lineFragmentPadding = 0`). The width is floored to
    /// match the app's render-time container width
    /// (`MessageTextView.sizeThatFits` measures the wrapped case at
    /// `pw.rounded(.down)`).
    private func layout(_ attributed: NSAttributedString, width: CGFloat) -> Layout {
        let contentStorage = NSTextContentStorage()
        contentStorage.textStorage = NSTextStorage(attributedString: attributed)
        let tlm = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(tlm)
        let container = NSTextContainer(
            size: NSSize(width: width.rounded(.down), height: .greatestFiniteMagnitude)
        )
        container.lineFragmentPadding = 0
        tlm.textContainer = container
        tlm.ensureLayout(for: tlm.documentRange)
        let usedHeight = ceil(tlm.usageBoundsForTextContainer.height)
        return Layout(
            tlm: tlm, container: container,
            contentStorage: contentStorage, usedHeight: usedHeight
        )
    }

    /// The base font used for message text and pill sizing.
    private var baseFont: NSFont { NSFont.systemFont(ofSize: NSFont.systemFontSize) }

    /// Builds a resolved (pill-substituted) attributed string exactly as
    /// `MessageBubbleContent` → `MessageTextView` would, for an incoming bubble.
    private func resolvedIncoming(_ source: NSAttributedString) -> NSAttributedString {
        MessageTextView.applyColorOverrides(
            source, foreground: .labelColor, linkColor: .linkColor,
            pillStyle: .messageDefault
        )
    }

    /// A source attributed string with a `matrix.to` user mention over `mentionText`
    /// at the very start, so the resulting pill lands on the first (and, when
    /// short, the last) line.
    private func mentionSource(
        mentionText: String = "Sample User",
        trailing: String = " sent a short message to the room"
    ) -> NSAttributedString {
        let full = mentionText + trailing
        let src = NSMutableAttributedString(
            string: full,
            attributes: [.font: baseFont]
        )
        src.addAttribute(
            .link,
            value: URL(string: "https://matrix.to/#/@sample:matrix.org")!,
            range: NSRange(location: 0, length: (mentionText as NSString).length)
        )
        return src
    }

    // MARK: - 1. Mention-pill vertical padding

    /// A mention line grows by two points so its capsule can have one point of
    /// additional inset at both the top and bottom.
    @Test func mentionPillAddsVerticalPaddingToLineHeight() {
        let plain = layout(
            NSAttributedString(string: "Sample User wrote something", attributes: [.font: baseFont]),
            width: 600
        )

        let resolved = resolvedIncoming(mentionSource(trailing: " wrote something"))
        let withPill = layout(resolved, width: 600)

        var foundPill = false
        resolved.enumerateAttribute(.attachment, in: NSRange(location: 0, length: resolved.length)) { value, _, _ in
            if value is PillTextAttachment { foundPill = true }
        }
        #expect(foundPill, "Expected the mention to be substituted with a PillTextAttachment")

        let lineGrowth = withPill.usedHeight - plain.usedHeight
        #expect(
            lineGrowth >= 1.5 && lineGrowth <= 2.5,
            "Pill line grew by \(lineGrowth)pt instead of approximately 2pt."
        )
    }

    /// Attachment bounds add two points to the font line and remain centered
    /// around its visual midline.
    @Test func pillAttachmentBoundsAddCenteredVerticalPadding() {
        let pill = PillTextAttachment(
            userId: "@sample:matrix.org", displayName: "Sample User",
            font: baseFont, style: .messageDefault, prefixSigil: "@"
        )
        let bounds = pill.bounds
        let lineHeight = baseFont.ascender - baseFont.descender
        let midline = (baseFont.ascender + baseFont.descender) / 2
        #expect(
            abs(bounds.height - lineHeight - 2) <= 0.5,
            "Pill height \(bounds.height)pt does not include 2pt of vertical padding."
        )
        #expect(
            abs(bounds.midY - midline) <= 0.5,
            "Pill midline \(bounds.midY) is not centered on the font midline \(midline)."
        )

        let labelFont = NSFont.systemFont(ofSize: baseFont.pointSize - 2, weight: .bold)
        let labelHeight = ("@Sample User" as NSString)
            .size(withAttributes: [.font: labelFont]).height
        #expect(
            bounds.height >= labelHeight + 2,
            "Pill bounds \(bounds.height)pt leave less than 1pt above and below the \(labelHeight)pt label."
        )
    }

    @Test func pillBoundsLeaveSpaceAtTheLabelEdges() {
        let label = NSTextField(labelWithString: "#Apple")
        label.font = .systemFont(ofSize: baseFont.pointSize - 2, weight: .bold)
        let pillSize = PillAttachmentView.measureSize(
            displayName: "Apple", font: baseFont, prefixSigil: "#"
        )

        #expect(
            pillSize.width >= label.intrinsicContentSize.width + 14,
            "Pill width \(pillSize.width)pt does not allow room for the label and its internal/outer padding."
        )
    }

    /// A mention pill must render through TextKit's attachment-image path:
    /// ``PillTextAttachment/image(for:attributes:location:textContainer:)``
    /// rasterizes the live ``PillAttachmentView`` on demand. On macOS 27.2
    /// `NSTextView` draws even view-backed attachments through this path
    /// (view hosting does not engage — Apple's own TextKit sample app shows
    /// the same), so this is the path every pill in the app renders through.
    /// It exercises the full chain — view provider, `loadView`, pill view
    /// construction, rasterization — so a #184-class wiring regression fails
    /// here first.
    @Test func mentionPillRendersViaAttachmentImageFallback() {
        let resolved = resolvedIncoming(mentionSource(trailing: " wrote something"))

        // Find the pill attachment and its character offset in the string.
        var pill: PillTextAttachment?
        var pillOffset = NSNotFound
        resolved.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: resolved.length)
        ) { value, range, _ in
            if let attachment = value as? PillTextAttachment {
                pill = attachment
                pillOffset = range.location
            }
        }
        #expect(pill != nil, "No PillTextAttachment in the resolved mention string.")

        // Build a TextKit 2 stack so the attachment can be asked for its
        // image with a real text location, as the layout manager would.
        let contentStorage = NSTextContentStorage()
        contentStorage.textStorage = NSTextStorage(attributedString: resolved)
        let layoutManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(layoutManager)
        let container = NSTextContainer(
            size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude)
        )
        container.lineFragmentPadding = 0
        layoutManager.textContainer = container

        guard let pill, pillOffset != NSNotFound,
            let pillLocation = contentStorage.location(
                contentStorage.documentRange.location, offsetBy: pillOffset
            )
        else {
            Issue.record("Could not locate the pill character in the text content storage.")
            return
        }

        let image = pill.image(
            for: pill.bounds,
            attributes: [.font: baseFont],
            location: pillLocation,
            textContainer: container
        )
        #expect(image != nil, "image(for:) returned no rasterization of the pill.")
        if let image {
            #expect(
                image.size == pill.bounds.size,
                "Rasterized pill size \(image.size) does not match attachment bounds \(pill.bounds.size)."
            )
        }
    }

    /// The pill's ``PillTextAttachmentViewProvider`` must load a live
    /// ``PillAttachmentView``. Where TextKit hosts attachment views (macOS 26
    /// behavior, and macOS 27.2 whenever the OS engages it again), this is
    /// the object that lands in the text view.
    @Test func mentionPillViewProviderLoadsPillView() {
        let resolved = resolvedIncoming(mentionSource(trailing: " wrote something"))

        var pill: PillTextAttachment?
        resolved.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: resolved.length)
        ) { value, _, _ in
            if let attachment = value as? PillTextAttachment { pill = attachment }
        }
        guard let pill else {
            #expect(pill != nil, "No PillTextAttachment in the resolved mention string.")
            return
        }

        let contentStorage = NSTextContentStorage()
        contentStorage.textStorage = NSTextStorage(attributedString: resolved)
        let locationManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(locationManager)
        let container = NSTextContainer(
            size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude)
        )
        locationManager.textContainer = container
        let location = contentStorage.documentRange.location

        let provider = pill.viewProvider(
            for: nil, location: location, textContainer: container
        )
        #expect(provider is PillTextAttachmentViewProvider, "Attachment returned the wrong view provider.")
        provider?.loadView()
        #expect(
            provider?.view is PillAttachmentView,
            "View provider did not load a PillAttachmentView."
        )
    }

    // MARK: - Pasted URLs are not pills

    /// Whether the resolved string contains a mention pill attachment.
    private func hasPill(_ resolved: NSAttributedString) -> Bool {
        var found = false
        resolved.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: resolved.length)
        ) { value, _, _ in
            if value is PillTextAttachment { found = true }
        }
        return found
    }

    /// A pasted `matrix.to` room link whose visible text is the URL itself
    /// must stay a plain tappable link, not become a pill reading
    /// `@https://...`.
    @Test func pastedMatrixToRoomURLStaysALink() {
        let text = "get in https://matrix.to/#/%23appletalk:matrix.org"
        let src = NSAttributedString(matrixMarkdown: text)
        let resolved = resolvedIncoming(src)

        #expect(!hasPill(resolved))
        let urlRange = (resolved.string as NSString)
            .range(of: "https://matrix.to/#/%23appletalk:matrix.org")
        #expect(urlRange.location != NSNotFound)
        #expect(
            resolved.attribute(.link, at: urlRange.location, effectiveRange: nil)
                as? URL
                == URL(string: "https://matrix.to/#/%23appletalk:matrix.org")
        )
    }

    /// Same guarantee for the HTML path: plain-text URLs in
    /// `formatted_body` stay links.
    @Test func pastedMatrixToRoomURLInHTMLStaysALink() {
        let src = NSAttributedString(matrixHTML:
            "get in https://matrix.to/#/%23appletalk:matrix.org"
        )!
        let resolved = resolvedIncoming(src)

        #expect(!hasPill(resolved))
        let urlRange = (resolved.string as NSString)
            .range(of: "https://matrix.to/#/%23appletalk:matrix.org")
        #expect(urlRange.location != NSNotFound)
        #expect(
            resolved.attribute(.link, at: urlRange.location, effectiveRange: nil)
                as? URL
                == URL(string: "https://matrix.to/#/%23appletalk:matrix.org")
        )
    }

    /// A typed-out user ID (link text is the ID, not a URL) still pills,
    /// carrying the user ID for profile taps.
    @Test func bareUserIdLinkTextStillPills() {
        let text = "@bob:example.com"
        let src = NSMutableAttributedString(
            string: "hi \(text)", attributes: [.font: baseFont]
        )
        src.addAttribute(
            .link,
            value: URL(string: "https://matrix.to/#/@bob:example.com")!,
            range: (src.string as NSString).range(of: text)
        )
        let resolved = resolvedIncoming(src)

        #expect(hasPill(resolved))
        #expect(
            resolved.attribute(.mentionTargetID, at: 3, effectiveRange: nil)
                as? String == "@bob:example.com"
        )
    }

    // MARK: - Blockquote icon attachment

    /// Resolving a message with a blockquote must substitute the `\u{FFFC}`
    /// marker for a ``QuoteTextAttachment`` carrying a bitmap fallback, and the
    /// quoted text must keep the message foreground (not muted).
    @Test func blockquoteMarkerSubstitutedWithQuoteIcon() {
        let src = NSAttributedString(matrixHTML:
            "<blockquote><p>quoted text</p></blockquote>"
        )!
        let resolved = resolvedIncoming(src)

        var found = false
        var fallbackImage: NSImage?
        resolved.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: resolved.length)
        ) { value, _, _ in
            if let quote = value as? QuoteTextAttachment {
                found = true
                fallbackImage = quote.image
            }
        }
        #expect(found, "Expected the blockquote marker to be substituted with a QuoteTextAttachment")
        #expect(
            fallbackImage != nil,
            "QuoteTextAttachment should carry a bitmap fallback for offscreen measurement stacks."
        )

        let textRange = (resolved.string as NSString).range(of: "quoted")
        let color = resolved.attribute(
            .foregroundColor, at: textRange.location, effectiveRange: nil
        ) as? NSColor
        #expect(
            color?.isEqual(NSColor.labelColor) ?? false,
            "Quoted text should keep the message foreground, not be muted."
        )
    }

    /// Direct unit invariant: a quote icon's attachment bounds must fit inside
    /// the font line box (top ≤ ascender, bottom ≥ descender) so it can never
    /// overhang whatever line it lands on.
    @Test func quoteAttachmentBoundsFitWithinFontLineBox() {
        let quote = QuoteTextAttachment(
            fontSize: baseFont.pointSize,
            tint: Color(nsColor: .labelColor)
        )
        let bounds = quote.bounds
        #expect(
            bounds.maxY <= baseFont.ascender + 0.5,
            "Quote icon top \(bounds.maxY) exceeds font ascender \(baseFont.ascender) — overhangs the line box."
        )
        #expect(
            bounds.minY >= baseFont.descender - 0.5,
            "Quote icon bottom \(bounds.minY) is below font descender \(baseFont.descender) — overhangs the line box."
        )
    }

    /// A pill's rendered glyphs must scale with the surrounding font size. The
    /// pill view draws its label at `fontSize − 2`; rasterizing the view at two
    /// font sizes must therefore produce proportionally taller output. If it
    /// does not, the glyphs are drawn at a fixed size and stretch inside the
    /// font-sized attachment bounds — the defect that surfaces once the
    /// timeline text-zoom enlarges the message font.
    @Test func mentionPillContentScalesWithFontSize() {
        func renderedPixelHeight(fontSize: CGFloat) -> Int {
            let view = PillAttachmentView(
                displayName: "Sample User", userId: "@sample:matrix.org",
                style: .messageDefault, prefixSigil: "@", fontSize: fontSize
            )
            view.setFrameSize(view.intrinsicContentSize)
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return 0 }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return bitmap.pixelsHigh
        }
        let small = renderedPixelHeight(fontSize: NSFont.systemFontSize)
        let large = renderedPixelHeight(fontSize: NSFont.systemFontSize * 2)
        #expect(small > 0 && large > 0, "Pill failed to render.")
        #expect(
            Double(large) > Double(small) * 1.6,
            "Pill render height barely grew (\(small)px → \(large)px): the glyphs are not drawn at the target font size, so the pill stretches inside the font-sized bounds and reads as distorted."
        )
    }

    // MARK: - 2. Fractional-width wrapping determinism

    /// Text height must be measured at the same integral width the container is
    /// rendered at. Measuring at a fractional `pw` while the live container ends
    /// up at `floor(pw)` makes a boundary line wrap one extra line on screen that
    /// the measured height never accounted for — clipping the last line.
    ///
    /// Here we assert the measured height (at `floor(w)`) fully contains the text
    /// laid out at that same render width across a sweep of fractional widths.
    @Test func textHeightMeasuredAtRenderWidthAcrossFractionalWidths() {
        let body = "the quick brown fox jumps over the lazy dog again "
            + "and again to make this message wrap onto several lines"
        let attributed = NSAttributedString(matrixMarkdown: body)

        // Sweep sub-point widths around a plausible bubble content width.
        for tenths in 0..<60 {
            let width = 300.0 + CGFloat(tenths) / 10.0
            let laid = layout(attributed, width: width)
            // Re-layout at exactly the floored render width and confirm the
            // reported (floored) used height contains it — i.e. no extra wrap
            // beyond what was measured.
            let renderWidth = width.rounded(.down)
            laid.container.size = NSSize(width: renderWidth, height: .greatestFiniteMagnitude)
            laid.tlm.ensureLayout(for: laid.tlm.documentRange)
            let renderHeight = ceil(laid.tlm.usageBoundsForTextContainer.height)
            #expect(
                laid.usedHeight >= renderHeight,
                "At width \(width): measured \(laid.usedHeight)pt < rendered \(renderHeight)pt — last line clips."
            )
        }
    }

    // MARK: - 3. Re-measurement on resize (narrower width must grow height)

    /// After a window resize the timeline re-measures visible rows at the new
    /// width. A message that wraps must report a *taller* height at a narrower
    /// width — the regression guard for rows keeping their old (too-short)
    /// height after a resize and clipping the re-wrapped text.
    @Test func wrappingMessageHeightGrowsAsWidthShrinks() {
        let body = "the quick brown fox jumps over the lazy dog again and again "
            + "so that this message must wrap onto several lines when it is narrow"
        let attributed = NSAttributedString(matrixMarkdown: body)
        let wide = layout(attributed, width: 520).usedHeight
        let narrow = layout(attributed, width: 240).usedHeight
        #expect(
            narrow > wide,
            "Height at 240pt (\(narrow)pt) is not greater than at 520pt (\(wide)pt); a resize to a narrower width would keep the old, too-short height and clip the re-wrapped text."
        )
    }

    /// A fresh `NSHostingController` measures a wrapping row taller at a narrower
    /// width. The timeline reuses one measurement host for speed, but reusing it
    /// *across a width change* returns the previous width's height — an
    /// `NSHostingController` re-measures on a content change (why text-zoom works)
    /// but not on a bare proposal change. That is why the timeline discards its
    /// host before a full re-measure on window resize; this guards the primitive
    /// that fix relies on.
    @Test func measurementHostIsWidthSensitiveWhenFresh() {
        func measure(width: CGFloat) -> CGFloat {
            let host = NSHostingController(rootView: AnyView(
                Text("the quick brown fox jumps over the lazy dog again and again "
                    + "so that this message wraps onto several lines when it is narrow")
                    .frame(maxWidth: 500, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            ))
            host.sizingOptions = [.standardBounds]
            return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        }
        #expect(
            measure(width: 180) > measure(width: 480),
            "A narrower width must yield a taller measured row."
        )
    }

    // MARK: - 4. Link-preview card height determinism

    /// A variable-height link card must derive its height synchronously from the
    /// shared card cache, so the detached measurement host (whose async image
    /// load never runs) computes the same card height the live cell renders.
    @Test func linkCardHeightIsDeterministicFromCache() {
        let url = URL(string: "https://example.com/deterministic-\(UUID().uuidString)")!

        // Unresolved: placeholder height.
        let placeholderHeight = measuredHeight(
            LinkPreviewView(url: url, isOutgoing: false, messageID: "m1"), width: 400
        )

        // Resolved wide banner: stable, independent of message/instance.
        LinkPreviewView.cardCache.set(.banner(aspect: 2.0), forKey: url)
        let resolvedA = measuredHeight(
            LinkPreviewView(url: url, isOutgoing: false, messageID: "m2"), width: 400
        )
        let resolvedB = measuredHeight(
            LinkPreviewView(url: url, isOutgoing: true, messageID: "m3"), width: 400
        )
        #expect(resolvedA == resolvedB, "Card height must not depend on the message/instance.")
        #expect(
            resolvedA != placeholderHeight,
            "Card height must reflect the resolved aspect ratio, not the pre-load placeholder."
        )

        // Portrait aspect yields a taller card — height is genuinely aspect-driven.
        let tallURL = URL(string: "https://example.com/tall-\(UUID().uuidString)")!
        LinkPreviewView.cardCache.set(.banner(aspect: 0.5), forKey: tallURL)
        let tall = measuredHeight(
            LinkPreviewView(url: tallURL, isOutgoing: false, messageID: "m4"), width: 400
        )
        #expect(tall > resolvedA, "A portrait image should yield a taller card than a wide one.")
    }

    /// An unavailable link resolves to a hidden (zero-height) card.
    @Test func unavailableLinkCardIsHidden() {
        let url = URL(string: "https://example.com/gone-\(UUID().uuidString)")!
        LinkPreviewView.cardCache.set(.unavailable, forKey: url)
        let height = measuredHeight(
            LinkPreviewView(url: url, isOutgoing: false, messageID: "m1"), width: 400
        )
        #expect(height <= 1, "An unavailable link preview must collapse to zero height, got \(height)pt.")
    }

    /// A compact (favicon/globe) card has a fixed, deterministic height distinct
    /// from a hidden card.
    @Test func compactLinkCardHeightIsFixed() {
        let url = URL(string: "https://example.com/compact-\(UUID().uuidString)")!
        LinkPreviewView.cardCache.set(.compact, forKey: url)
        let a = measuredHeight(
            LinkPreviewView(url: url, isOutgoing: false, messageID: "m1"), width: 400
        )
        let b = measuredHeight(
            LinkPreviewView(url: url, isOutgoing: true, messageID: "m2"), width: 400
        )
        #expect(a == b, "Compact card height must be deterministic.")
        #expect(a > 1, "Compact card must have a non-zero height.")
    }

    // MARK: - Hosting Measurement Helper

    /// The height a detached `NSHostingController` reports for `view` at `width`.
    private func measuredHeight(_ view: some View, width: CGFloat) -> CGFloat {
        let host = NSHostingController(rootView: view)
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }
}
