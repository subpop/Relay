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

import MatrixRTC
import SwiftUI

/// The Behavior tab of the Settings window, providing toggles and pickers for
/// privacy, timeline display, media, and calling preferences.
struct SettingsBehaviorTab: View {
    @AppStorage("safety.sendReadReceipts") private var sendReadReceipts = true
    @AppStorage("safety.sendTypingNotifications") private var sendTypingNotifications = true
    @AppStorage("safety.mediaPreviewMode") private var mediaPreviewMode = MediaPreviewMode.privateOnly
    @AppStorage("behavior.showURLPreviews") private var showURLPreviews = true
    @AppStorage("behavior.includeURLPreviewThumbnails") private var includeURLPreviewThumbnails = true
    @State private var excludedDomains = LinkPreviewSkipList.domains()
    @State private var newExcludedDomain = ""
    @AppStorage("behavior.animateGIFs") private var animateGIFs = GIFAnimationMode.onHover
    @AppStorage("behavior.alwaysLoadNewest") private var alwaysLoadNewest = true
    @AppStorage("behavior.showMembershipEvents") private var showMembershipEvents = true
    @AppStorage("behavior.showStateEvents") private var showStateEvents = true
    @AppStorage("analytics.giphy.optIn") private var giphyAnalyticsOptIn = false
    @AppStorage(RelayClient.shareFocusStatusKey) private var shareFocusStatus = false
    @AppStorage(CallJoinChoice.preferredIntentKey) private var preferredCallIntent = CallApplication.Intent.video
    @AppStorage(CallVideoFormat.defaultsKey) private var callVideoFormat = CallVideoFormat.automatic
    @Environment(RelayClient.self) private var client

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $sendReadReceipts) {
                    Text("Send Read Receipts")
                    Text("When disabled, Relay sends a private receipt instead: other members can't see what you've read, but unread counts stay accurate everywhere.")
                }
                Toggle("Send Typing Notifications", isOn: $sendTypingNotifications)
                Toggle(isOn: $shareFocusStatus) {
                    Text("Share Focus Status")
                    Text("When a Focus with Relay's filter turns on, people in your rooms see you as unavailable. Add the filter in System Settings › Focus.")
                }
                .onChange(of: shareFocusStatus) { _, isSharing in
                    // Stop showing a current Focus as soon as sharing is off.
                    if !isSharing { Task { await client.endFocusPresence() } }
                }
                Toggle(isOn: $giphyAnalyticsOptIn) {
                    Text("Personalize GIF Search Results")
                    Text("When enabled, Relay uses an anonymous identifier to improve search results sent to GIPHY. When disabled, no identifier is sent at all.")
                    Link("GIPHY Privacy Policy", destination: URL(string: "https://support.giphy.com/hc/en-us/articles/360032872931-GIPHY-Privacy-Policy")!).font(.caption)
                }
            } header: {
                Text("Privacy")
                Text("Public read receipts and typing indicators are visible to other members in a room.")
            } footer: {
            }

            Section {
                Toggle(isOn: $alwaysLoadNewest) {
                    Text("Always Load Newest Messages")
                    Text("When disabled, rooms open at your last read position so you can catch up on missed messages.")
                }
                Toggle("Show Membership & Profile Changes", isOn: $showMembershipEvents)
                Toggle("Show Room State Changes", isOn: $showStateEvents)
            } header: {
                Text("Timeline")
            }

            Section {
                Toggle(isOn: $showURLPreviews) {
                    Text("Show URL Previews")
                    Text("Show a preview card for links in messages.")
                }
                Toggle(isOn: $includeURLPreviewThumbnails) {
                    Text("Include Thumbnail Image")
                    Text("When enabled, include a preview of the web page.")
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Always Hide Thumbnails for These Domains")
                        .font(.headline)
                    Text("Thumbnails are always hidden for these domains and their subdomains, even when Include Thumbnail Image is enabled.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        TextField("Add domain (e.g. youtube.com)", text: $newExcludedDomain)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(addExcludedDomain)

                        Button("Add", action: addExcludedDomain)
                            .disabled(newExcludedDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    ForEach(excludedDomains, id: \.self) { domain in
                        HStack {
                            Text(domain)
                            Spacer()
                            Button("Remove \(domain)", systemImage: "xmark") {
                                removeExcludedDomain(domain)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("Link Previews")
                Text("Choose whether to show link preview cards and their thumbnail images.")
            }

            Section {
                Picker("Animate Images", selection: $animateGIFs) {
                    ForEach(GIFAnimationMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }

                Picker("Show Media Previews In", selection: $mediaPreviewMode) {
                    ForEach(MediaPreviewMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
            } header: {
                Text("Media")
                Text("Hidden previews can always be revealed by clicking on the media.")
            }

            Section {
                Picker("Start Calls With", selection: $preferredCallIntent) {
                    Text("Video").tag(CallApplication.Intent.video)
                    Text("Audio Only").tag(CallApplication.Intent.audio)
                }
                .pickerStyle(.radioGroup)

                Picker(selection: $callVideoFormat) {
                    ForEach(CallVideoFormat.allCases) { format in
                        Text(format.label).tag(format)
                    }
                } label: {
                    Text("Video Format")
                    Text("Automatic sends your camera as VP8, which every app can play, and screen shares as H.264, which your Mac encodes in hardware. H.264 and HEVC use less power and send your camera at up to its full resolution; people whose apps can't play them get VP8 when the call server supports it.")
                }
            } header: {
                Text("Calling")
                Text("The Call button starts or joins calls this way; its menu offers the other. Calls where everyone is audio-only are always joined with audio only.")
            }
        }
        .formStyle(.grouped)
    }

    private func addExcludedDomain() {
        let domain = newExcludedDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !domain.isEmpty, !excludedDomains.contains(domain) else { return }
        excludedDomains.append(domain)
        LinkPreviewSkipList.setDomains(excludedDomains)
        newExcludedDomain = ""
    }

    private func removeExcludedDomain(_ domain: String) {
        excludedDomains.removeAll { $0 == domain }
        LinkPreviewSkipList.setDomains(excludedDomains)
    }
}

// MARK: - GIF Animation Mode

/// Controls when GIF images animate in the timeline.
enum GIFAnimationMode: String, CaseIterable {
    case always
    case onHover
    case never

    var label: String {
        switch self {
        case .always: "Always"
        case .onHover: "On hover"
        case .never: "Never"
        }
    }
}

// MARK: - Media Preview Mode

enum MediaPreviewMode: String, CaseIterable {
    case allRooms
    case privateOnly

    var label: String {
        switch self {
        case .allRooms: "All rooms"
        case .privateOnly: "Private rooms only"
        }
    }
}

#Preview {
    TabView {
        SettingsBehaviorTab()
            .tabItem { Label("Behavior", systemImage: "gearshape") }
    }
    .frame(width: 480)
    .environment(RelayClient())
}
