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

@testable import Relay
import Testing

@Suite
struct CallParticipantFeedTests {
    private let camera = CallParticipant(
        id: "q7Xh+base64/Identity", displayName: "Alice",
        isCameraEnabled: false, isMicrophoneEnabled: true, isSpeaking: true,
        isUnmapped: true, exposesE2EE: true)

    @Test func cameraFeedIsIdentifiedByIdentity() {
        #expect(camera.id == "q7Xh+base64/Identity")
        #expect(camera.identity == camera.id)
        #expect(camera.feed == .camera)
    }

    @Test func screenFeedHasItsOwnIdentifier() {
        let screen = camera.screenFeed()
        #expect(screen.id != camera.id)
        #expect(screen.identity == camera.identity)
        #expect(screen.feed == .screen)
    }

    @Test func feedIdentifiersRoundTrip() {
        let screenParse = CallParticipant.parse(camera.screenFeed().id)
        #expect(screenParse.identity == camera.identity)
        #expect(screenParse.feed == .screen)
        let cameraParse = CallParticipant.parse(camera.id)
        #expect(cameraParse.identity == camera.identity)
        #expect(cameraParse.feed == .camera)
    }

    @Test func screenFeedShowsVideoAndKeepsSecurityFlags() {
        let screen = camera.screenFeed()
        #expect(screen.isCameraEnabled)
        #expect(!screen.isSpeaking)
        #expect(screen.displayName == "Alice")
        #expect(screen.isUnmapped)
        #expect(screen.exposesE2EE)
    }
}
