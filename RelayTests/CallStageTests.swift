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
struct CallStageTests {
    private static func camera(_ id: String) -> CallParticipant {
        CallParticipant(
            id: id, displayName: id, isCameraEnabled: true,
            isMicrophoneEnabled: true, isSpeaking: false)
    }

    private let alice = Self.camera("alice")
    private let bob = Self.camera("bob")
    private let carol = Self.camera("carol")

    @Test func noShareOrPinKeepsTheUsualLayout() {
        let stage = CallStage(feeds: [alice, bob, carol], pinnedID: nil)
        #expect(stage.main == nil)
        #expect(stage.others == [alice, bob, carol])
    }

    @Test func sharedScreenTakesTheMainArea() {
        let screen = bob.screenFeed()
        let stage = CallStage(feeds: [alice, bob, screen], pinnedID: nil)
        #expect(stage.main == screen)
        #expect(stage.others == [alice, bob])
    }

    @Test func pinnedFeedTakesTheMainAreaOverAShare() {
        let screen = bob.screenFeed()
        let stage = CallStage(feeds: [alice, bob, screen], pinnedID: alice.id)
        #expect(stage.main == alice)
        #expect(stage.others == [bob, screen])
    }

    @Test func pinningACameraWithoutSharesUsesTheMainArea() {
        let stage = CallStage(feeds: [alice, bob, carol], pinnedID: carol.id)
        #expect(stage.main == carol)
        #expect(stage.others == [alice, bob])
    }

    @Test func pinThatLeftFallsBackToTheShare() {
        let screen = bob.screenFeed()
        let stage = CallStage(feeds: [alice, bob, screen], pinnedID: "gone")
        #expect(stage.main == screen)
    }

    @Test func singleFeedNeedsNoMainArea() {
        let stage = CallStage(feeds: [alice], pinnedID: alice.id)
        #expect(stage.main == nil)
        #expect(stage.others == [alice])
    }
}
