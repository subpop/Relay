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

import CoreGraphics
@testable import Relay
import Testing

@Suite
struct SelfViewCornerTests {
    private let size = CGSize(width: 800, height: 600)

    @Test(arguments: [
        (CGPoint(x: 10, y: 10), SelfViewCorner.topLeading),
        (CGPoint(x: 790, y: 10), .topTrailing),
        (CGPoint(x: 10, y: 590), .bottomLeading),
        (CGPoint(x: 790, y: 590), .bottomTrailing),
        (CGPoint(x: 401, y: 299), .topTrailing),
    ])
    func dragSnapsToTheNearestCorner(point: CGPoint, expected: SelfViewCorner) {
        #expect(SelfViewCorner.nearest(to: point, in: size) == expected)
    }

    @Test func dragFlungPastTheWindowStillSnaps() {
        #expect(SelfViewCorner.nearest(to: CGPoint(x: -200, y: 900), in: size) == .bottomLeading)
    }

    @Test func onlyTopCornersAreTop() {
        #expect(SelfViewCorner.allCases.filter(\.isTop) == [.topLeading, .topTrailing])
    }
}
