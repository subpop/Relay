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

/// A capsule over the call reporting a connection problem or its
/// recovery. Informational only: the call keeps running underneath.
struct CallConnectionBanner: View {
    let notice: CallConnectionNotice

    var body: some View {
        Label {
            Text(notice.message)
                .font(.callout)
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: notice.systemImage)
                .foregroundStyle(notice.isWarning ? .orange : .green)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial.opacity(0.8), in: Capsule())
        .padding(.horizontal)
        .accessibilityElement(children: .combine)
    }
}

#Preview("Offline") {
    CallConnectionBanner(notice: .offline)
        .padding()
        .background(.black)
}

#Preview("Rejoining") {
    CallConnectionBanner(notice: .rejoining)
        .padding()
        .background(.black)
}

#Preview("Reconnecting") {
    CallConnectionBanner(notice: .reconnecting)
        .padding()
        .background(.black)
}

#Preview("Reconnected") {
    CallConnectionBanner(notice: .reconnected)
        .padding()
        .background(.black)
}
