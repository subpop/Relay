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

/// Relay-level display classification for direct chats.
///
/// MatrixKit's `SDRoom.isDirect` is spec-pure (`m.direct` account
/// data only). For display and behavior defaults, Relay additionally treats
/// a room as DM-like when it has no public alias and the server reports two
/// or fewer joined members. An unknown count cannot establish a DM because
/// lazy-loaded member lists may be incomplete.
enum RoomPresentation {
    static func presentsAsDirect(
        isDirect: Bool, isSpace: Bool, canonicalAlias: String?, joinedMemberCount: Int?
    ) -> Bool {
        isDirect || (!isSpace && canonicalAlias == nil
            && joinedMemberCount.map { $0 <= 2 } == true)
    }
}
