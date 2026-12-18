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

import MatrixRTC
import SwiftUI

/// Popover content explaining why calls can't be made in a room, shown
/// from the Call button and the call menu commands.
struct CallUnavailableView: View {
    let explanation: CallButtonState.Explanation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(explanation.title)
                .font(.headline)
            Text(explanation.message)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                HelpLink(anchor: "making-calls")
            }
        }
        .padding()
        .frame(width: 280)
    }
}

#Preview("Server unsupported") {
    if let explanation = CallButtonState(.serverUnsupported, serverName: "matrix.org").explanation {
        CallUnavailableView(explanation: explanation)
    }
}

#Preview("Not permitted") {
    if let explanation = CallButtonState(.notPermitted).explanation {
        CallUnavailableView(explanation: explanation)
    }
}
