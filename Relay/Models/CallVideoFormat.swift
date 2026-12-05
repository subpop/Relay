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

import Foundation

/// The video codec Relay sends the camera and screen shares in (Settings ›
/// Behavior › Calling). MatrixRTC leaves codecs to the clients, and the
/// call server forwards video as sent, so viewers must be able to decode it.
enum CallVideoFormat: String, CaseIterable, Identifiable {
    /// Played by every client and encoded by the Mac in hardware.
    case h264
    case hevc
    case vp8

    /// The `UserDefaults` key for the chosen format.
    nonisolated static let defaultsKey = "calling.videoFormat"

    var id: Self { self }

    /// The format chosen in Settings, or ``h264``.
    nonisolated static var current: CallVideoFormat {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(Self.init) ?? .h264
    }

    var label: String {
        switch self {
        case .h264: String(localized: "H.264", comment: "Call video format setting: the H.264 codec")
        case .hevc: String(localized: "HEVC (H.265)", comment: "Call video format setting: the HEVC codec")
        case .vp8: String(localized: "VP8", comment: "Call video format setting: the VP8 codec")
        }
    }

    /// The tallest camera picture to send: as much as the camera gives, up
    /// to 4K, in the codecs the Mac encodes in hardware; 720p in VP8, which
    /// it encodes in software. LiveKit scales down from there for viewers
    /// and networks that need less.
    var maxCameraHeight: Int {
        self == .vp8 ? 720 : 2160
    }

    /// The size to capture a camera offering `formats` at: its largest
    /// 16:9 format that runs at 30 fps within ``maxCameraHeight``, else its
    /// largest such format of any shape. Nil when none runs at 30 fps.
    func cameraCaptureSize(from formats: [CameraFormat]) -> CameraFormat? {
        let usable = formats.filter { $0.maxFrameRate >= 30 && $0.height <= maxCameraHeight }
        let widescreen = usable.filter { abs(Double($0.width) / Double($0.height) - 16.0 / 9.0) < 0.05 }
        let byArea: (CameraFormat, CameraFormat) -> Bool = { $0.width * $0.height < $1.width * $1.height }
        return widescreen.max(by: byArea) ?? usable.max(by: byArea)
    }

    /// The most bits per second to send camera video `height` pixels tall
    /// at 30 fps, in the hardware codecs; nil in VP8, which keeps LiveKit's
    /// lower presets to spare the CPU. Well above LiveKit's presets (3 Mbps
    /// at 1080p), which visibly soften detail; congestion control still
    /// sends less when the network can't carry it.
    func cameraBitrate(height: Int) -> Int? {
        guard self != .vp8 else { return nil }
        return switch height {
        case ...360: 600_000
        case ...720: 2_500_000
        case ...1080: 6_000_000
        case ...1440: 10_000_000
        default: 16_000_000
        }
    }

    /// The LiveKit codec name to send video in.
    var codecName: String {
        switch self {
        case .h264: "h264"
        case .hevc: "h265"
        case .vp8: "vp8"
        }
    }
}

/// A camera capture format's size and top frame rate.
struct CameraFormat: Equatable {
    let width: Int
    let height: Int
    let maxFrameRate: Double
}
