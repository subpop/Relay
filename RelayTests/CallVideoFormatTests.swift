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

    @Test func hevcIsSentAsH265() {
        #expect(VideoCodec.from(name: CallVideoFormat.hevc.codecName) == .h265)
    }
}
