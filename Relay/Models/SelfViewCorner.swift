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

/// The corner of the call window the self view floats in. Dragging the
/// self view snaps it to the nearest corner; the choice is remembered.
enum SelfViewCorner: String, CaseIterable, Identifiable {
    case topLeading
    case topTrailing
    case bottomLeading
    case bottomTrailing

    /// The `UserDefaults` key for the chosen corner.
    nonisolated static let defaultsKey = "calling.selfViewCorner"

    var id: Self { self }

    var alignment: Alignment {
        switch self {
        case .topLeading: .topLeading
        case .topTrailing: .topTrailing
        case .bottomLeading: .bottomLeading
        case .bottomTrailing: .bottomTrailing
        }
    }

    var isTop: Bool { self == .topLeading || self == .topTrailing }

    /// The command that moves the self view here.
    var moveTitle: String {
        switch self {
        case .topLeading:
            String(localized: "Move to Top Left", comment: "Call window: move the self view to a corner")
        case .topTrailing:
            String(localized: "Move to Top Right", comment: "Call window: move the self view to a corner")
        case .bottomLeading:
            String(localized: "Move to Bottom Left", comment: "Call window: move the self view to a corner")
        case .bottomTrailing:
            String(localized: "Move to Bottom Right", comment: "Call window: move the self view to a corner")
        }
    }

    /// The corner of a `size` area nearest `point`.
    static func nearest(to point: CGPoint, in size: CGSize) -> SelfViewCorner {
        let isLeading = point.x < size.width / 2
        let isTop = point.y < size.height / 2
        return switch (isTop, isLeading) {
        case (true, true): .topLeading
        case (true, false): .topTrailing
        case (false, true): .bottomLeading
        case (false, false): .bottomTrailing
        }
    }
}
