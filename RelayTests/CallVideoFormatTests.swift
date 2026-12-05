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

import LiveKit
@testable import Relay
import Testing

@Suite
struct CallVideoFormatTests {
    @Test(arguments: CallVideoFormat.allCases)
    func everyFormatNamesALiveKitCodec(format: CallVideoFormat) {
        #expect(VideoCodec.from(name: format.codecName) != nil)
    }

    @Test func hardwareFormatsSendTheCameraUpTo4K() {
        #expect(CallVideoFormat.vp8.maxCameraHeight == 720)
        #expect(CallVideoFormat.h264.maxCameraHeight == 2160)
        #expect(CallVideoFormat.hevc.maxCameraHeight == 2160)
    }

    /// A Continuity Camera–like set: 4:3 stills, 16:9 video up to 4K.
    private static let formats = [
        CameraFormat(width: 640, height: 480, maxFrameRate: 30),
        CameraFormat(width: 1280, height: 720, maxFrameRate: 60),
        CameraFormat(width: 1920, height: 1080, maxFrameRate: 30),
        CameraFormat(width: 1920, height: 1440, maxFrameRate: 30),
        CameraFormat(width: 3840, height: 2160, maxFrameRate: 30),
        CameraFormat(width: 4032, height: 3024, maxFrameRate: 15),
    ]

    @Test func hardwareFormatsCaptureTheLargestWidescreenFormat() {
        #expect(CallVideoFormat.h264.cameraCaptureSize(from: Self.formats)?.height == 2160)
        #expect(CallVideoFormat.hevc.cameraCaptureSize(from: Self.formats)?.height == 2160)
    }

    @Test func vp8CapturesAt720p() {
        #expect(CallVideoFormat.vp8.cameraCaptureSize(from: Self.formats)
            == CameraFormat(width: 1280, height: 720, maxFrameRate: 60))
    }

    @Test func slowFormatsAreSkipped() {
        let formats = [
            CameraFormat(width: 1920, height: 1080, maxFrameRate: 30),
            CameraFormat(width: 3840, height: 2160, maxFrameRate: 15),
        ]
        #expect(CallVideoFormat.h264.cameraCaptureSize(from: formats)?.height == 1080)
    }

    @Test func nonWidescreenCameraUsesItsLargestFormat() {
        let formats = [
            CameraFormat(width: 640, height: 480, maxFrameRate: 30),
            CameraFormat(width: 1280, height: 960, maxFrameRate: 30),
        ]
        #expect(CallVideoFormat.h264.cameraCaptureSize(from: formats)?.height == 960)
    }

    @Test func bitrateRisesWithResolutionAboveLiveKitsPresets() {
        let format = CallVideoFormat.h264
        let heights = [360, 720, 1080, 1440, 2160]
        let rates = heights.compactMap { format.cameraBitrate(height: $0) }
        #expect(rates == rates.sorted())
        #expect(Set(rates).count == heights.count)
        #expect((format.cameraBitrate(height: 1080) ?? 0) > 3_000_000)
    }

    @Test func vp8KeepsLiveKitsBitrates() {
        #expect(CallVideoFormat.vp8.cameraBitrate(height: 720) == nil)
    }

    @Test func hevcIsSentAsH265() {
        #expect(VideoCodec.from(name: CallVideoFormat.hevc.codecName) == .h265)
    }
}
