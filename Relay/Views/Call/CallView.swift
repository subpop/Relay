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

// MARK: - Caption Helpers

/// Word-aware wrapping for closed-caption text. Greedy fills lines up to
/// `lineLength` characters, breaking only on whitespace; if a single word
/// exceeds `lineLength` it hard-breaks (rare for English speech, common
/// for URLs). Keeps only the last `maxLines` lines so the most recent
/// words always survive.
///
/// Defaults follow Netflix's Timed Text Style Guide for English subtitles:
/// **42 characters per line, max 2 lines visible**. Source:
/// <https://partnerhelp.netflixstudios.com/hc/en-us/articles/360051554394>
fileprivate func wrapForCaptions(_ text: String, lineLength: Int = 42, maxLines: Int = 2) -> String {
    let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
    guard !words.isEmpty else { return "" }

    var lines: [String] = []
    var current = ""

    func push(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { lines.append(trimmed) }
    }

    for word in words {
        // Hard-break a word that's individually longer than the line.
        if word.count > lineLength {
            if !current.isEmpty { push(current); current = "" }
            var remaining = Substring(word)
            while remaining.count > lineLength {
                push(String(remaining.prefix(lineLength)))
                remaining = remaining.dropFirst(lineLength)
            }
            current = String(remaining)
            continue
        }

        let candidate = current.isEmpty ? word : current + " " + word
        if candidate.count > lineLength {
            push(current)
            current = word
        } else {
            current = candidate
        }
    }
    push(current)

    if lines.count > maxLines {
        lines = Array(lines.suffix(maxLines))
    }
    return lines.joined(separator: "\n")
}

/// CC-styled caption rectangle used by both the 1:1 layout and the group
/// `ParticipantTile`. White on near-opaque black with a hairline edge and
/// a tight glyph shadow — readable against any video frame.
///
/// Renders each visible line as a separate `Text` view in a VStack:
///
/// - Stable (committed) lines are identified by their content. They use
///   asymmetric move-edge transitions so older lines slide off the top
///   and new lines slide in from the bottom.
/// - The bottom (in-progress) line uses a constant id `captionCurrentLine`
///   so its character-level revisions are recognised as content changes
///   on the same view rather than an insert/remove pair.
/// - `clipShape` cuts the move animations to the rounded background so
///   they look like content scrolling inside the caption box.
///
/// The box hugs its widest visible line — a `frame(maxWidth: 540)` caps
/// the upper bound but the rect shrinks for shorter content because no
/// child claims `.infinity` width.
fileprivate func captionStrip(_ text: String) -> some View {
    let allLines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    // Netflix style: max 2 visible lines. Older content rolls off the top.
    let visibleLines = Array(allLines.suffix(2))
    let stableLines = Array(visibleLines.dropLast())
    let currentLine = visibleLines.last

    // No transitions, no animations — captions roll up by simply
    // updating in place. Any fade or move on a fast-changing live caption
    // reads as visual noise; instant updates are calmer.
    return VStack(spacing: 2) {
        ForEach(stableLines, id: \.self) { line in
            captionLineText(line)
        }
        if let currentLine, !currentLine.isEmpty {
            captionLineText(currentLine)
                .id("captionCurrentLine")
        }
    }
    .transaction { $0.animation = nil }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(
        Color.black.opacity(0.85),
        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
    )
    .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
    )
    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    .frame(maxWidth: 540)
    .fixedSize(horizontal: false, vertical: true)
}

/// One styled caption line. `.lineLimit(1)` is safe because
/// `wrapForCaptions` already breaks long text on word boundaries; this
/// also lets the VStack hug its widest line for a snug box width.
@ViewBuilder
fileprivate func captionLineText(_ text: String) -> some View {
    Text(text)
        .font(.system(.title3, design: .default, weight: .semibold))
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .lineLimit(1)
        .shadow(color: .black.opacity(0.9), radius: 1)
}

/// Renders a LiveKit audio/video call with a FaceTime-inspired design.
///
/// The call opens in its own borderless window (`.windowStyle(.plain)`).
/// When connected, the remote participant's video fills the window with
/// a small self-view PiP overlay and a translucent floating control bar.
struct CallView: View {
    // `let` — not `@State`. The view model is a reference-typed
    // `@Observable` class owned by `CallManager`; wrapping it in `@State`
    // caused SwiftUI's `StoredLocationBase` to reinitialise the storage on
    // every parent re-render of `CallWindowView`, which surfaces as
    // recursive `StoredLocationBase.beginUpdate` calls during the layout
    // transaction and eventually the "more Update Constraints in Window
    // passes than there are views" fault.
    let viewModel: any CallViewModelProtocol
    /// Joins the call again after ``CallState/leftForSleep``.
    var onRejoin: () -> Void = {}
    var onDismiss: () -> Void

    /// Connecting-phase label that has stuck around long enough to be
    /// worth showing the user. Updated from
    /// ``CallViewModelProtocol/connectingPhase`` with a ~300 ms reveal
    /// delay so brief phases on a fast network never flash on screen.
    @State private var visibleConnectingPhase: String?
    /// The feed the user clicked to show in the main area.
    @State private var pinnedFeedID: String?
    /// Whether the one-to-one video fills the window, cropping its edges,
    /// rather than fitting whole. Set by pinching or View › Fill Call Window.
    @AppStorage(CallView.fillsVideoKey) private var fillsVideo = false

    /// The `UserDefaults` key for ``fillsVideo``.
    nonisolated static let fillsVideoKey = "calling.fillsVideo"
    /// The corner the self view floats in; dragging it snaps to another.
    @AppStorage(SelfViewCorner.defaultsKey) private var selfViewCorner = SelfViewCorner.bottomTrailing
    /// How far the self view is being dragged.
    @GestureState private var selfViewDrag: CGSize = .zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The connected view's size, to find the corner a drag ends nearest.
    @State private var callAreaSize: CGSize = .zero
    /// Strip feeds scrolled out of view: they show no video, so LiveKit
    /// pauses receiving it.
    @State private var hiddenStripFeedIDs: Set<String> = []
    // NOTE: The earlier implementation auto-hid the control bar after a
    // timeout using a `controlsVisible` @State + `.animation(.easeInOut(..),
    // value: controlsVisible)` on the control bar's opacity, plus a
    // `.onHover` toggle. That produced the "more Update Constraints in
    // Window passes than there are views" crash: the implicit animation
    // pushed the AppKit `NSAnimationContext.runAnimationGroup` path which
    // invalidated `StoredLocationBase` during an already-running layout
    // pass on the hosting window. The control bar is now always visible.

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch viewModel.state {
            case .idle:
                preparingView

            case .connecting:
                connectingView

            case .connected:
                connectedView

            case .disconnected:
                // Clean ending — close the window immediately. No overlay,
                // no "Dismiss" button. Background cleanup (leave event,
                // LiveKit teardown) continues in disconnect()'s task.
                Color.clear
                    .task { onDismiss() }

            case .failed(let message):
                // Errors still show the overlay so the user can read what
                // went wrong before dismissing.
                endedOverlay(
                    title: "Call Failed",
                    systemImage: "exclamationmark.triangle.fill",
                    isError: true,
                    detail: message
                )

            case .ended(let message):
                endedOverlay(
                    title: "Call Ended",
                    systemImage: "phone.down.fill",
                    isError: false,
                    detail: message
                )

            case .leftForSleep:
                endedOverlay(
                    title: "Call Ended",
                    systemImage: "moon.fill",
                    isError: false,
                    detail: String(localized: "You left the call when your Mac went to sleep."),
                    onRejoin: onRejoin
                )
            }

            // Connection banner.
            if let notice = viewModel.connectionNotice {
                // Sit below the 1:1 participant name capsule by reserving
                // its space.
                let belowNameBar = viewModel.state == .connected
                    && viewModel.participants.count < 2
                VStack(spacing: 8) {
                    if belowNameBar {
                        participantNameBar.hidden()
                    }
                    CallConnectionBanner(notice: notice)
                        .padding(.top, belowNameBar ? 0 : nil)
                    Spacer()
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .animation(motion, value: viewModel.connectionNotice)
        .onChange(of: viewModel.connectionNotice) { _, notice in
            if let notice {
                AccessibilityNotification.Announcement(notice.message).post()
            }
        }
        .onChange(of: viewModel.participants.filter { $0.feed == .screen }) { old, new in
            for feed in new where !old.contains(where: { $0.id == feed.id }) {
                let name = ParticipantTile.personName(for: feed)
                AccessibilityNotification.Announcement(String(
                    localized: "\(name) started sharing their screen",
                    comment: "VoiceOver announcement in a call")).post()
            }
            for feed in old where !new.contains(where: { $0.id == feed.id }) {
                let name = ParticipantTile.personName(for: feed)
                AccessibilityNotification.Announcement(String(
                    localized: "\(name) stopped sharing their screen",
                    comment: "VoiceOver announcement in a call")).post()
            }
        }
        // Wide enough for the control bar at its widest (microphone and
        // camera with source menus, three buttons) with a margin each side.
        .frame(minWidth: 420, minHeight: 480)
    }

    // MARK: - Connected View (FaceTime-style)

    @ViewBuilder
    private var connectedView: some View {
        ZStack {
            // Background gradient gives tiles something nicer to float on
            // than pure black; keeps the FaceTime-on-Mac feel.
            LinearGradient(
                colors: [Color(white: 0.08), Color(white: 0.02)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            // A shared screen or pinned feed → main area plus a strip.
            // 1 remote → primary video fills.
            // 2+ remotes → polished tile grid of remotes only.
            let stage = CallStage(feeds: viewModel.participants, pinnedID: pinnedFeedID)
            if let main = stage.main {
                stageLayout(main: main, others: stage.others)
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                    .padding(.bottom, 96)
            } else if viewModel.participants.count >= 2 {
                remoteTilesGrid
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                    .padding(.bottom, 96)   // leave room for control bar + PiP
            } else {
                primaryVideo
                    .ignoresSafeArea()

                // Participant name at top (1:1 only — tiles label themselves)
                VStack {
                    participantNameBar
                    Spacer()
                }

                // Captions for the primary remote, pinned above the control
                // bar so they don't crowd the PiP. Same CC styling as tiles.
                if let firstRemote = viewModel.participants.first,
                   let raw = viewModel.captions[firstRemote.id]?
                       .trimmingCharacters(in: .whitespacesAndNewlines),
                   !raw.isEmpty {
                    VStack {
                        Spacer()
                        captionStrip(wrapForCaptions(raw))
                            .padding(.bottom, 92)
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }
            }

            // Self-view PiP — always present, in the user's chosen corner.
            // Drag it to snap to another corner, or use its context menu.
            if let localID = viewModel.localParticipantID {
                let corner = selfViewCorner
                VStack(alignment: corner.alignment.horizontal, spacing: 8) {
                    if viewModel.isLocalScreenShareEnabled, !corner.isTop {
                        sharingChip
                    }
                    selfViewPiP(id: localID)
                    if viewModel.isLocalScreenShareEnabled, corner.isTop {
                        sharingChip
                    }
                }
                .animation(motion, value: viewModel.isLocalScreenShareEnabled)
                .offset(selfViewDrag)
                .gesture(
                    DragGesture(coordinateSpace: .named(Self.callAreaSpace))
                        .updating($selfViewDrag) { value, drag, _ in
                            drag = value.translation
                        }
                        // The snap is instant: the video inside is an AppKit
                        // view that never animates, so an animated snap left
                        // the self view's backing trailing behind its video.
                        .onEnded { value in
                            selfViewCorner = .nearest(to: value.predictedEndLocation, in: callAreaSize)
                        }
                )
                .contextMenu {
                    ForEach(SelfViewCorner.allCases) { option in
                        Button(option.moveTitle) { selfViewCorner = option }
                        .disabled(option == corner)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner.alignment)
                .padding(12)
                // Clear of the control bar at the bottom, and of the strip of
                // other feeds above a shared screen at the top.
                .padding(.bottom, corner.isTop ? 0 : 72)
                .padding(.top, corner.isTop && stage.main != nil ? 98 : 0)
            }

            // Floating control bar at bottom (always visible).
            VStack {
                Spacer()
                controlBar
            }
            .padding(.bottom, 16)
        }
        // Layout changes from the call itself (people joining or leaving, a
        // share taking the main area) animate. The video views never do:
        // see ``VideoRendererView``.
        .animation(motion, value: viewModel.participants.map(\.id))
        .animation(motion, value: pinnedFeedID)
        .coordinateSpace(.named(Self.callAreaSpace))
        .onGeometryChange(for: CGSize.self) { $0.size } action: { callAreaSize = $0 }
    }

    /// The connected view's coordinate space, for self-view drags.
    private static let callAreaSpace = "callArea"

    /// The call window's layout animation, or none with Reduce Motion.
    private var motion: Animation? {
        reduceMotion ? nil : .smooth(duration: 0.3)
    }

    // MARK: - Primary Video

    @ViewBuilder
    private var primaryVideo: some View {
        if let firstRemote = viewModel.participants.first {
            FittedVideoView(viewModel: viewModel, participantID: firstRemote.id, fills: fillsVideo) {
                participantPlaceholder(firstRemote)
            }
            .id(firstRemote.id)
            // The video is an AppKit view; a clear layer above it takes the
            // pinch. Pinching out fills the window, pinching in fits. The
            // layer catches clicks too, so it also drags the window, as the
            // window background does.
            .overlay {
                Color.clear
                    .contentShape(.rect)
                    .gesture(MagnifyGesture().onEnded { value in
                        if value.magnification > 1.1 {
                            fillsVideo = true
                        } else if value.magnification < 0.9 {
                            fillsVideo = false
                        }
                    })
                    .simultaneousGesture(WindowDragGesture())
                    .allowsWindowActivationEvents(true)
            }
        } else {
            // No remote participants yet — waiting
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                Text("Waiting for others to join…")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
    }

    // MARK: - Remote Tiles Grid (2+ remotes)

    /// Polished grid of every remote participant. The local view always
    /// stays in the PiP overlay; remotes tile across the main area.
    @ViewBuilder
    private var remoteTilesGrid: some View {
        GeometryReader { geo in
            let remotes = viewModel.participants
            let layout = Self.gridLayout(count: remotes.count, in: geo.size)
            VStack(spacing: 8) {
                ForEach(0..<layout.rows, id: \.self) { row in
                    HStack(spacing: 8) {
                        ForEach(0..<layout.cols, id: \.self) { col in
                            let idx = row * layout.cols + col
                            if idx < remotes.count {
                                pinButton(for: remotes[idx]) {
                                    ParticipantTile(
                                        viewModel: viewModel,
                                        participant: remotes[idx]
                                    )
                                }
                                .id(remotes[idx].id)
                            } else {
                                Color.clear
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Main Area (shared screen or pinned feed)

    /// The main feed large, the others in a strip above it. Clicking a
    /// strip feed pins it to the main area; clicking the main feed
    /// unpins it, so a shared screen takes the main area again.
    @ViewBuilder
    private func stageLayout(main: CallParticipant, others: [CallParticipant]) -> some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(others) { feed in
                        pinButton(for: feed) {
                            ParticipantTile(
                                viewModel: viewModel, participant: feed, isCompact: true,
                                showsVideo: !hiddenStripFeedIDs.contains(feed.id))
                        }
                        .frame(width: 160, height: 90)
                        .onScrollVisibilityChange(threshold: 0.01) { isVisible in
                            if isVisible {
                                hiddenStripFeedIDs.remove(feed.id)
                            } else {
                                hiddenStripFeedIDs.insert(feed.id)
                            }
                        }
                        .id(feed.id)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .frame(height: 90)

            Group {
                if pinnedFeedID == main.id {
                    Button {
                        withAnimation(motion) { pinnedFeedID = nil }
                    } label: {
                        ParticipantTile(
                            viewModel: viewModel, participant: main, showsCaptions: false,
                            labelAlignment: selfViewCorner == .bottomLeading ? .bottomTrailing : .bottomLeading)
                    }
                    .buttonStyle(.plain)
                    .help(Text("Unpin", comment: "Call window: tooltip on the pinned feed in the main area"))
                    .accessibilityLabel(ParticipantTile.displayName(for: main))
                    .accessibilityHint(Text(
                        "Unpins this from the main area", comment: "Call window: VoiceOver hint on the pinned feed"))
                } else {
                    ParticipantTile(
                        viewModel: viewModel, participant: main, showsCaptions: false,
                        labelAlignment: selfViewCorner == .bottomLeading ? .bottomTrailing : .bottomLeading)
                }
            }
            .overlay(alignment: .bottom) {
                stageCaptions
                    .padding(.horizontal, 8)
                    .padding(.bottom, 44)
                    .allowsHitTesting(false)
            }
            .id(main.id)
        }
    }

    /// Everyone's captions over the main area, named: the main feed may be
    /// a shared screen while the people speaking are in the strip.
    private var stageCaptions: some View {
        VStack(spacing: 6) {
            ForEach(viewModel.participants.filter { $0.feed == .camera }) { speaker in
                if let raw = viewModel.captions[speaker.identity]?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !raw.isEmpty {
                    VStack(spacing: 2) {
                        Text(ParticipantTile.personName(for: speaker))
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .shadow(color: .black, radius: 2)
                        captionStrip(wrapForCaptions(raw))
                    }
                }
            }
        }
    }

    /// `tile` as a button that pins `feed` to the main area.
    private func pinButton(for feed: CallParticipant, @ViewBuilder tile: () -> some View) -> some View {
        Button {
            withAnimation(motion) { pinnedFeedID = feed.id }
        } label: {
            tile()
        }
        .buttonStyle(.plain)
        .help(Text("Show in Main Area", comment: "Call window: tooltip on a participant or shared screen tile"))
        .accessibilityLabel(ParticipantTile.displayName(for: feed))
        .accessibilityHint(Text("Shows this in the main area", comment: "Call window: VoiceOver hint on a tile"))
    }

    /// Over the self view while sharing: says so, with a way to stop.
    private var sharingChip: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.on.rectangle")
                .accessibilityHidden(true)
            Text("You’re Sharing", comment: "Call window: shown while the user shares their screen")
            Button(String(localized: "Stop", comment: "Call window: stop sharing the screen")) {
                Task { try? await viewModel.toggleScreenShare() }
            }
            .buttonStyle(.glassProminent)
            .tint(.red)
            .controlSize(.small)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .glassEffect(.regular, in: .capsule)
    }

    /// Picks rows×cols for `count` tiles given the available size.
    /// Mirrors FaceTime-on-Mac's preferences: 2 side-by-side when wide,
    /// 2x2 for 3–4, 2x3/3x2 for 5–6, 3x3 for 7–9.
    private static func gridLayout(count: Int, in size: CGSize) -> (rows: Int, cols: Int) {
        guard count > 0 else { return (1, 1) }
        let isLandscape = size.width >= size.height
        switch count {
        case 1: return (1, 1)
        case 2: return isLandscape ? (1, 2) : (2, 1)
        case 3, 4: return (2, 2)
        case 5, 6: return isLandscape ? (2, 3) : (3, 2)
        case 7, 8, 9: return (3, 3)
        default:
            let cols = Int(ceil(Double(count).squareRoot()))
            let rows = Int(ceil(Double(count) / Double(cols)))
            return (rows, cols)
        }
    }

    // MARK: - Self-View PiP

    @ViewBuilder
    private func selfViewPiP(id: String) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .darkGray))

            if viewModel.isLocalScreenShareEnabled, viewModel.isPresenterOverlayOn {
                // Presenter Overlay puts us into the shared screen, so that's
                // what others see of us: show it rather than the camera.
                let screenID = CallParticipant.screenID(for: id)
                VideoRendererView(viewModel: viewModel, participantID: screenID) {
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.title2)
                        .foregroundStyle(.white.opacity(0.5))
                }
                .id(screenID)
                .help(Text("What others see with Presenter Overlay", comment: "Call window: tooltip on the self view while Presenter Overlay is on"))
                .accessibilityLabel(Text("Your shared screen with Presenter Overlay", comment: "Call window: VoiceOver label on the self view while Presenter Overlay is on"))
            } else if viewModel.isLocalCameraEnabled {
                VideoRendererView(viewModel: viewModel, participantID: id) {
                    Image(systemName: "person.fill")
                        .font(.title2)
                        .foregroundStyle(.white.opacity(0.5))
                }
                .id(id)
            } else {
                Image(systemName: "person.fill")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .frame(width: 120, height: 90)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
    }

    // MARK: - Participant Name Bar

    @ViewBuilder
    private var participantNameBar: some View {
        if let first = viewModel.participants.first {
            HStack {
                if first.isSpeaking {
                    Image(systemName: "waveform")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                Text(first.displayName ?? first.id)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial.opacity(0.8), in: Capsule())
            .padding(.top, 12)
        }
    }

    // MARK: - Control Bar

    @ViewBuilder
    private var controlBar: some View {
        // Each control is its own Liquid Glass shape; the container renders
        // them together so they read as one floating group over the video.
        GlassEffectContainer {
            HStack(spacing: 20) {
                // Microphone: split control (toggle + source menu) when more than
                // one input is available, otherwise a plain toggle.
                if viewModel.availableAudioInputs.count > 1 {
                    micSplitControl
                } else {
                    controlButton(
                        icon: viewModel.isLocalMicrophoneEnabled ? "mic.fill" : "mic.slash.fill",
                        isActive: viewModel.isLocalMicrophoneEnabled,
                        help: viewModel.isLocalMicrophoneEnabled ? "Mute" : "Unmute"
                    ) {
                        Task { try? await viewModel.toggleMicrophone() }
                    }
                }

                // Camera: split control (toggle + source menu) when more than one
                // camera is available, otherwise a plain toggle.
                if viewModel.availableCameras.count > 1 {
                    cameraSplitControl
                } else {
                    controlButton(
                        icon: viewModel.isLocalCameraEnabled ? "video.fill" : "video.slash.fill",
                        isActive: viewModel.isLocalCameraEnabled,
                        help: viewModel.isLocalCameraEnabled ? "Camera Off" : "Camera On"
                    ) {
                        Task { try? await viewModel.toggleCamera() }
                    }
                }

                // Share screen: the system picker chooses what to share.
                Button {
                    Task { try? await viewModel.toggleScreenShare() }
                } label: {
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.title3)
                        .foregroundStyle(viewModel.isLocalScreenShareEnabled ? .black : .white)
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .glassEffect(
                    viewModel.isLocalScreenShareEnabled ? .regular.tint(.white).interactive() : .regular.interactive(),
                    in: .circle)
                .help(viewModel.isLocalScreenShareEnabled
                    ? Text("Stop Sharing", comment: "Call control: stop sharing the screen")
                    : Text("Share Screen", comment: "Call control: share a screen, window or app"))
                .accessibilityLabel(viewModel.isLocalScreenShareEnabled
                    ? Text("Stop Sharing", comment: "Call control: stop sharing the screen")
                    : Text("Share Screen", comment: "Call control: share a screen, window or app"))
                .disabled(viewModel.state != .connected)

                // Live captions toggle (on-device speech-to-text via SpeechAnalyzer)
                Button {
                    let next = !viewModel.isCaptionsEnabled
                    Task { await viewModel.setCaptionsEnabled(next) }
                } label: {
                    Image(systemName: viewModel.isCaptionsEnabled ? "captions.bubble.fill" : "captions.bubble.fill")
                        .font(.title3)
                        .foregroundStyle(viewModel.isCaptionsEnabled ? .black : .white)
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .glassEffect(
                    viewModel.isCaptionsEnabled ? .regular.tint(.white).interactive() : .regular.interactive(),
                    in: .circle)
                .help(viewModel.isCaptionsEnabled ? "Hide Captions" : "Show Captions")

                // End call
                Button {
                    // Disconnect — the .disconnected case in `body` calls
                    // onDismiss() immediately so the window closes.
                    Task { await viewModel.disconnect() }
                } label: {
                    Image(systemName: "phone.down.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 48)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.tint(.red).interactive(), in: .circle)
                .help("End Call")
            }
        }
    }

    /// A split control: the camera on/off toggle on the left and a disclosure
    /// caret on the right that opens the camera-source menu — one capsule,
    /// sharing the on/off tint. Used when more than one camera is available.
    /// The menu refreshes the device list each time it opens so a camera
    /// connected mid-call (e.g. an iPhone via Continuity) shows up.
    private var cameraSplitControl: some View {
        HStack(spacing: 0) {
            Button {
                Task { try? await viewModel.toggleCamera() }
            } label: {
                Image(systemName: viewModel.isLocalCameraEnabled ? "video.fill" : "video.slash.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(viewModel.isLocalCameraEnabled ? "Camera Off" : "Camera On")

            Rectangle()
                .fill(Color.white.opacity(0.25))
                .frame(width: 1, height: 22)

            Menu {
                Picker("Camera", selection: cameraSelectionBinding) {
                    ForEach(viewModel.availableCameras) { camera in
                        Label(camera.name, systemImage: Self.cameraIcon(for: camera.kind))
                            .tag(camera.id as String?)
                    }
                }
                .pickerStyle(.inline)
                .onAppear { Task { await viewModel.refreshCameras() } }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Camera Source")
        }
        .glassEffect(Self.controlGlass(isActive: viewModel.isLocalCameraEnabled), in: .capsule)
    }

    /// Bridges the picker's selected id to `selectCamera`.
    private var cameraSelectionBinding: Binding<String?> {
        Binding(
            get: { viewModel.selectedCameraID },
            set: { newID in
                guard let newID,
                      let camera = viewModel.availableCameras.first(where: { $0.id == newID })
                else { return }
                Task { try? await viewModel.selectCamera(camera) }
            }
        )
    }

    private static func cameraIcon(for kind: CameraDevice.Kind) -> String {
        switch kind {
        case .continuity: return "iphone"
        case .external: return "web.camera"
        case .builtIn, .unknown: return "camera"
        }
    }

    /// Mic equivalent of ``cameraSplitControl``: the mute toggle plus a
    /// disclosure menu of audio inputs. Used when more than one input exists.
    private var micSplitControl: some View {
        HStack(spacing: 0) {
            Button {
                Task { try? await viewModel.toggleMicrophone() }
            } label: {
                Image(systemName: viewModel.isLocalMicrophoneEnabled ? "mic.fill" : "mic.slash.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(viewModel.isLocalMicrophoneEnabled ? "Mute" : "Unmute")

            Rectangle()
                .fill(Color.white.opacity(0.25))
                .frame(width: 1, height: 22)

            Menu {
                Picker("Microphone", selection: audioInputSelectionBinding) {
                    ForEach(viewModel.availableAudioInputs) { input in
                        Label(input.name, systemImage: "mic")
                            .tag(input.id as String?)
                    }
                }
                .pickerStyle(.inline)
                .onAppear { Task { await viewModel.refreshAudioInputs() } }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Microphone Source")
        }
        .glassEffect(Self.controlGlass(isActive: viewModel.isLocalMicrophoneEnabled), in: .capsule)
    }

    private var audioInputSelectionBinding: Binding<String?> {
        Binding(
            get: { viewModel.selectedAudioInputID },
            set: { newID in
                guard let newID,
                      let input = viewModel.availableAudioInputs.first(where: { $0.id == newID })
                else { return }
                Task { try? await viewModel.selectAudioInput(input) }
            }
        )
    }

    @ViewBuilder
    private func controlButton(icon: String, isActive: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(Self.controlGlass(isActive: isActive), in: .circle)
        .help(help)
    }

    /// Clear glass while a mic or camera is on, red-tinted while it's off.
    private static func controlGlass(isActive: Bool) -> Glass {
        isActive ? .regular.interactive() : .regular.tint(.red).interactive()
    }

    // MARK: - Participant Placeholder

    @ViewBuilder
    private func participantPlaceholder(_ participant: CallParticipant) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "person.fill")
                .font(.system(size: 64))
                .foregroundStyle(.white.opacity(0.3))
            Text(participant.displayName ?? participant.id)
                .font(.title2.weight(.medium))
                .foregroundStyle(.white.opacity(0.6))
        }
    }

    // MARK: - Preparing View

    @ViewBuilder
    private var preparingView: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
                .controlSize(.large)
                .tint(.white)
            Text("Contacting call server…")
                .font(.headline)
                .foregroundStyle(.white.opacity(0.7))
            Button("Cancel") { onDismiss() }
                .buttonStyle(.bordered)
                .foregroundStyle(.white)
            Spacer()
        }
    }

    // MARK: - Connecting View

    @ViewBuilder
    private var connectingView: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
                .controlSize(.large)
                .tint(.white)
            Text("Joining call…")
                .font(.headline)
                .foregroundStyle(.white.opacity(0.7))
            // Step indicator — only appears once a phase has been the
            // current phase for ~300 ms. Hidden on fast networks.
            if let visibleConnectingPhase {
                Text(visibleConnectingPhase)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.55))
                    .transition(.opacity)
            }
            Button("Cancel") {
                Task { await viewModel.disconnect() }
            }
            .buttonStyle(.bordered)
            .foregroundStyle(.white)
            Spacer()
        }
        .animation(.easeInOut(duration: 0.2), value: visibleConnectingPhase)
        .onChange(of: viewModel.connectingPhase, initial: true) { _, newPhase in
            scheduleConnectingPhaseReveal(newPhase)
        }
    }

    /// Reveals `phase` as the visible connecting-phase label after a
    /// short delay (~300 ms). If `connectingPhase` changes again before
    /// the delay fires, the previous phase is never shown — so brief
    /// steps on a fast network don't flash on screen.
    private func scheduleConnectingPhaseReveal(_ phase: String?) {
        guard let phase else {
            visibleConnectingPhase = nil
            return
        }
        // Already showing it — nothing to do.
        if visibleConnectingPhase == phase { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            // Confirm the view model is still on the same phase before
            // committing it to the visible state.
            if viewModel.connectingPhase == phase {
                visibleConnectingPhase = phase
            }
        }
    }

    // MARK: - Failed Overlay
    //
    // Clean endings auto-close via `.disconnected` in `body`. This overlay
    // is for endings worth explaining (failures, declined calls, sleep), so
    // the user reads why before dismissing or rejoining.

    @ViewBuilder
    private func endedOverlay(
        title: String, systemImage: String, isError: Bool, detail: String? = nil,
        onRejoin: (() -> Void)? = nil
    ) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: systemImage)
                .font(.system(size: 40))
                .foregroundStyle(isError ? .red : .white.opacity(0.6))
            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
            if let detail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            if let onRejoin {
                HStack {
                    Button("Close") { onDismiss() }
                    Button("Rejoin", action: onRejoin)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 4)
            } else {
                Button("Dismiss") { onDismiss() }
                    .buttonStyle(.borderedProminent)
                    .tint(isError ? .red : .accentColor)
                    .padding(.top, 4)
            }
            Spacer()
        }
    }

}

// MARK: - Video Renderer

/// Isolates video-track observation into its own SwiftUI view so that
/// `videoTrackRevision` changes only invalidate THIS subtree rather than
/// the entire ``CallView`` hierarchy.
///
/// Previously `primaryVideo` and `selfViewPiP` both read
/// `viewModel.videoTrackRevision` directly in their view bodies, which
/// registered dependencies on the whole containing ZStack. Each track
/// update (camera publish, subscribe, etc.) then re-laid-out every
/// sibling view — and because the rendered video is an `NSViewRepresentable`
/// wrapping an AppKit `VideoView`, that triggered recursive
/// `setNeedsUpdateConstraints` calls on the hosting window, producing the
/// "more Update Constraints in Window passes than there are views" hang.
///
/// The `.id(participantID)` modifier on each usage site gives SwiftUI a
/// stable identity key so the renderer is reused across parent re-renders
/// instead of being torn down and recreated.
private struct VideoRendererView<Placeholder: View>: View {
    let viewModel: any CallViewModelProtocol
    let participantID: String
    @ViewBuilder let placeholder: () -> Placeholder

    var body: some View {
        // Reading videoTrackRevision here registers observation *only* on
        // this subtree — it is not read in any enclosing view.
        let _ = viewModel.videoTrackRevision
        Group {
            if let videoView = viewModel.makeVideoView(for: participantID) {
                videoView
            } else {
                placeholder()
            }
        }
        // AppKit video views lay out inside the hosting view's layout pass;
        // animating their frames re-entered layout until AppKit raised "more
        // Update Constraints in Window passes than there are views". They
        // move and resize instantly while the views around them animate.
        .transaction { $0.animation = nil }
    }
}

/// The one-to-one view's video: sized to the video's own shape and
/// centred, or, when `fills`, covering the window. Filling a window of
/// another shape crops the picture and enlarges what's left (a 16:9 camera
/// in a tall window loses most of its width and is magnified more than
/// twice); fitted, the whole picture shows at close to its own resolution.
/// Isolates `videoTrackRevision` like ``VideoRendererView``.
private struct FittedVideoView<Placeholder: View>: View {
    let viewModel: any CallViewModelProtocol
    let participantID: String
    let fills: Bool
    @ViewBuilder let placeholder: () -> Placeholder

    var body: some View {
        let _ = viewModel.videoTrackRevision
        Group {
            if let aspect = viewModel.videoAspectRatio(for: participantID),
               let videoView = viewModel.makeVideoView(for: participantID) {
                // The base takes exactly the space offered, so a filled video
                // overflows inside it and is clipped, rather than growing the
                // layout the self view and controls sit in. It's black, so a
                // fitted video is letterboxed in black.
                Color.black
                    .overlay {
                        videoView.aspectRatio(aspect, contentMode: fills ? .fill : .fit)
                    }
                    .clipped()
            } else {
                placeholder()
            }
        }
        // Instant, like ``VideoRendererView``.
        .transaction { $0.animation = nil }
    }
}

// MARK: - Participant Tile

/// A single tile in the remote-participants grid. Video (cropped to fill)
/// inside a rounded rect with a soft shadow, a name pill bottom-left, and
/// a faint outer glow when the participant is speaking. Mirrors the
/// FaceTime-on-Mac aesthetic: clean cards, no hard borders.
private struct ParticipantTile: View {
    let viewModel: any CallViewModelProtocol
    let participant: CallParticipant
    /// A small tile in the strip beside the main area: no captions.
    var isCompact = false
    /// Whether the tile shows its participant's captions; the main area
    /// shows everyone's instead.
    var showsCaptions = true
    /// Whether the tile shows video. Without a video view, LiveKit stops
    /// receiving the feed.
    var showsVideo = true
    /// Where the name label sits: bottom left, or bottom right to stay
    /// clear of a self view in the bottom-left corner.
    var labelAlignment: Alignment = .bottomLeading

    private static let cornerRadius: CGFloat = 14
    /// Aspect used for camera-off tiles or before the first frame arrives.
    private static let placeholderAspect: CGFloat = 16.0 / 9.0

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        // Re-evaluate when video tracks change so we pick up the real
        // dimensions after the first frame (RoomDelegate bumps
        // videoTrackRevision on streamState transitions).
        let _ = viewModel.videoTrackRevision
        let aspect: CGFloat = {
            if participant.isCameraEnabled,
               let live = viewModel.videoAspectRatio(for: participant.id) {
                return live
            }
            return Self.placeholderAspect
        }()

        ZStack(alignment: .bottomLeading) {
            // Card background — neutral so video looks at home.
            shape.fill(
                LinearGradient(
                    colors: [Color(white: 0.18), Color(white: 0.10)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )

            if showsVideo, participant.isCameraEnabled {
                VideoRendererView(viewModel: viewModel, participantID: participant.id) {
                    placeholder
                }
                .clipShape(shape)
            } else {
                placeholder
            }

            nameLabel
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: labelAlignment)

            // Live caption strip — only shown when captions are enabled and
            // this participant has recent transcribed text. Sits above the
            // name pill, centered horizontally. Uses the same shared
            // CC-styled helper as the 1:1 layout.
            if showsCaptions, !isCompact,
               let raw = viewModel.captions[participant.id]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                captionStrip(wrapForCaptions(raw))
                    .padding(.horizontal, 8)
                    .padding(.bottom, 44)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .transition(.opacity)
            }
        }
        // Tile sizes itself to the source video aspect, centered in the
        // grid cell. Surrounding cell area is transparent so the
        // background gradient shows through (no harsh letterbox).
        // Modifier order matters: shadow + overlay must apply to the
        // aspect-fitted shape, then the outer frame centers it in the cell.
        .aspectRatio(aspect, contentMode: .fit)
        .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
        .overlay(speakingGlow.allowsHitTesting(false))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Subviews

    @ViewBuilder
    private var placeholder: some View {
        VStack(spacing: 8) {
            Image(systemName: participant.feed == .screen ? "rectangle.on.rectangle" : "person.fill")
                .font(isCompact ? .title : .system(size: 44))
                .foregroundStyle(.white.opacity(0.35))
            // A compact tile's name pill already names it.
            if !isCompact {
                Text(Self.displayName(for: participant))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
                    .padding(.horizontal, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var nameLabel: some View {
        // Always show mic state next to the name. Filled mic icon when on,
        // slashed (red-tinted) when muted — mirrors FaceTime / Zoom badges.
        // Solid dark capsule for guaranteed contrast over any video frame —
        // .ultraThinMaterial blends into bright frames and the name vanishes.
        HStack(spacing: 6) {
            if participant.isUnmapped {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.yellow)
                    .help("This participant isn’t a member of the call. They may not be who they appear to be.")
                    .accessibilityLabel("Unverified participant")
            }
            if participant.exposesE2EE {
                Image(systemName: "lock.open.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .help("This participant’s app shares call audio and video outside end-to-end encryption, for example with a phone network.")
                    .accessibilityLabel("Not end-to-end encrypted")
            }
            if participant.feed == .screen {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: participant.isMicrophoneEnabled ? "mic.fill" : "mic.slash.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(participant.isMicrophoneEnabled ? .white : .red)
            }
            Text(Self.displayName(for: participant))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.55), in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
    }

    /// The feed's name: the participant's, or "<Name>’s Screen".
    static func displayName(for p: CallParticipant) -> String {
        let name = personName(for: p)
        return switch p.feed {
        case .camera: name
        case .screen:
            String(localized: "\(name)’s Screen", comment: "Call window: a participant's shared screen")
        }
    }

    /// Pulls a friendly name out of the participant: `displayName` if the
    /// SFU/JWT supplied one, otherwise the localpart of the Matrix user ID
    /// (`@andrew:matrix.example.com:DEVICE` → `andrew`). Falls back to the
    /// raw id if neither pattern matches.
    static func personName(for p: CallParticipant) -> String {
        if let dn = p.displayName, !dn.isEmpty { return dn }
        let id = p.identity
        // LiveKit identity layout used by Element Call:
        // `@<localpart>:<server>:<deviceId>` — strip server + device.
        if id.hasPrefix("@") {
            let body = id.dropFirst()
            if let colon = body.firstIndex(of: ":") {
                let localpart = body[..<colon]
                if !localpart.isEmpty { return String(localpart) }
            }
        }
        return id
    }

    @ViewBuilder
    private var speakingGlow: some View {
        // Outer soft ring + a quiet inner highlight, only when speaking.
        // Both compose with the existing card shape, no hard border.
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        if participant.isSpeaking {
            shape
                .stroke(Color.accentColor.opacity(0.85), lineWidth: 1.5)
                .shadow(color: .accentColor.opacity(0.55), radius: 10)
                .shadow(color: .accentColor.opacity(0.35), radius: 22)
        } else {
            shape.stroke(Color.white.opacity(0.04), lineWidth: 0.5)
        }
    }
}

// MARK: - Previews

#Preview("Preparing") {
    CallView(viewModel: PreviewCallViewModel(), onDismiss: {})
        .frame(width: 420, height: 540)
}

#Preview("Connected") {
    let vm = PreviewCallViewModel()
    return CallView(viewModel: vm, onDismiss: {})
        .frame(width: 420, height: 540)
        .task {
            try? await vm.connect()
        }
}

#Preview("Reconnecting") {
    let vm = PreviewCallViewModel()
    vm.state = .connected
    vm.localParticipantID = "@preview:matrix.org"
    vm.participants = [
        CallParticipant(
            id: "@alice:matrix.org", displayName: "Alice Smith",
            isCameraEnabled: true, isMicrophoneEnabled: true, isSpeaking: false),
    ]
    vm.connectionNotice = .reconnecting
    return CallView(viewModel: vm, onDismiss: {})
        .frame(width: 420, height: 540)
}

#Preview("Screen share") {
    let vm = PreviewCallViewModel()
    vm.state = .connected
    vm.localParticipantID = "@preview:matrix.org"
    let alice = CallParticipant(
        id: "@alice:matrix.org", displayName: "Alice Smith",
        isCameraEnabled: false, isMicrophoneEnabled: true, isSpeaking: true)
    let bob = CallParticipant(
        id: "@bob:matrix.org", displayName: "Bob Jones",
        isCameraEnabled: false, isMicrophoneEnabled: false, isSpeaking: false)
    vm.participants = [alice, alice.screenFeed(), bob]
    vm.isLocalScreenShareEnabled = true
    vm.captions = [alice.identity: "So this is the slide I wanted everyone to see"]
    return CallView(viewModel: vm, onDismiss: {})
        .frame(width: 720, height: 540)
}
