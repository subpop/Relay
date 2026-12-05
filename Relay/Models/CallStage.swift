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

/// Which call feed fills the main area, and which line up beside it.
///
/// A pinned feed takes the main area; otherwise a shared screen does, so
/// it's large enough to read. With neither, there is no main feed and the
/// call keeps its usual one-to-one or grid layout.
struct CallStage: Equatable {
    /// The feed in the main area, or nil for the usual layout.
    let main: CallParticipant?
    /// The other feeds, in call order.
    let others: [CallParticipant]

    init(feeds: [CallParticipant], pinnedID: String?) {
        let main = feeds.first { $0.id == pinnedID } ?? feeds.first { $0.feed == .screen }
        // A single feed already fills the window.
        if let main, feeds.count > 1 {
            self.main = main
            others = feeds.filter { $0.id != main.id }
        } else {
            self.main = nil
            others = feeds
        }
    }
}
