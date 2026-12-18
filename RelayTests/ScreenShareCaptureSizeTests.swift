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
struct ScreenShareCaptureSizeTests {
    @Test func smallContentIsCapturedAtNativePixels() {
        let size = ScreenShareController.captureSize(
            contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), scale: 2)
        #expect(size == CGSize(width: 1600, height: 1200))
    }

    @Test func retinaDisplayIsCappedOnTheLongEdge() {
        // A 5K display: 2560×1440 points at 2×.
        let size = ScreenShareController.captureSize(
            contentRect: CGRect(x: 0, y: 0, width: 2560, height: 1440), scale: 2)
        #expect(size == CGSize(width: 2560, height: 1440))
    }

    @Test func portraitContentIsCappedOnItsHeight() {
        let size = ScreenShareController.captureSize(
            contentRect: CGRect(x: 0, y: 0, width: 1000, height: 3000), scale: 1)
        #expect(size.height == 2560)
        #expect(size.width == 854)
    }

    @Test func dimensionsAreEven() {
        let size = ScreenShareController.captureSize(
            contentRect: CGRect(x: 0, y: 0, width: 333.3, height: 211.7), scale: 1)
        #expect(size.width.truncatingRemainder(dividingBy: 2) == 0)
        #expect(size.height.truncatingRemainder(dividingBy: 2) == 0)
    }
}
