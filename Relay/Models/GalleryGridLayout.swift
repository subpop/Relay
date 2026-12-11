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
import Foundation

/// Grid dimensions that use the largest square thumbnails that fit the available space.
struct GalleryGridLayout: Equatable {
    static let minimumItemSize: CGFloat = 50

    let columns: Int
    let rows: Int
    let itemSize: CGFloat
    let gridSize: CGSize

    static func fitting(count: Int, in availableSize: CGSize, spacing: CGFloat = 12) -> Self {
        guard count > 0 else {
            return Self(columns: 1, rows: 0, itemSize: minimumItemSize, gridSize: .zero)
        }

        var best: Self?
        for columns in 1...count {
            let rows = (count + columns - 1) / columns
            let width = max(0, availableSize.width - spacing * CGFloat(columns - 1))
            let height = max(0, availableSize.height - spacing * CGFloat(rows - 1))
            let itemSize = min(width / CGFloat(columns), height / CGFloat(rows))
            guard itemSize >= minimumItemSize else { continue }
            if let best, itemSize <= best.itemSize { continue }

            best = Self(
                columns: columns,
                rows: rows,
                itemSize: itemSize,
                gridSize: CGSize(
                    width: CGFloat(columns) * itemSize + spacing * CGFloat(columns - 1),
                    height: CGFloat(rows) * itemSize + spacing * CGFloat(rows - 1)
                )
            )
        }
        if let best { return best }

        let columns = min(
            count,
            max(1, Int((availableSize.width + spacing) / (minimumItemSize + spacing)))
        )
        let rows = (count + columns - 1) / columns
        return Self(
            columns: columns,
            rows: rows,
            itemSize: minimumItemSize,
            gridSize: CGSize(
                width: CGFloat(columns) * minimumItemSize + spacing * CGFloat(columns - 1),
                height: CGFloat(rows) * minimumItemSize + spacing * CGFloat(rows - 1)
            )
        )
    }
}
