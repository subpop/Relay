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

/// Whether calls are enabled in a room, and whether the local user may
/// turn them on or off, for the inspector's Calls setting.
struct CallSetting: Equatable {
    /// The room's `m.call` slot is open.
    var isEnabled: Bool
    /// The user may send `m.rtc.slot` state (open or close the slot).
    var canChange: Bool
    /// The user's homeserver can make calls. The setting is a room
    /// setting, so it applies to members on other homeservers either way.
    var homeserverSupportsCalls: Bool
}
