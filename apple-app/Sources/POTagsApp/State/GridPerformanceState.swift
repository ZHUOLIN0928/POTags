import Foundation
import SwiftUI
import CoreGraphics

/// 单单元格隔离选中令牌（O(1) 精准失效）：
/// 选中/取消选中某张照片时，仅翻转对应资产的令牌，其余 200+ 可见照片格零 SwiftUI 重算。
@MainActor
@Observable
public final class AssetSelectionToken {
    public var isSelected: Bool

    public init(isSelected: Bool = false) {
        self.isSelected = isSelected
    }
}

/// 隔离的框选矩形浮层状态：120Hz 拖动拉框仅重绘单个半透明选框，绝不触发 `PhotoGridView` 与网格重算。
@MainActor
@Observable
public final class MarqueeOverlayState {
    public var rect: CGRect?

    public init() {}
}

/// 非观察型照片墙数学几何盒：
/// - 用单个网格容器 `.onGeometryChange` 取代逐格 `.onGeometryChange`，滚动/缩放零 `@State` 失效风暴；
/// - 均匀方格布局下，任意点击命中与拉框相交均由 O(1) / O(K) 坐标算术直接算出，兼容已滚出视口的网格单元。
@MainActor
public final class PhotoGridLayoutMetrics {
    public var gridOrigin: CGPoint = CGPoint(x: 10, y: 72)
    public var gridWidth: CGFloat = 1020
    public var columnCount: Int = 5
    public let spacing: CGFloat = 2

    public init() {}

    public var cellSide: CGFloat {
        let cols = max(1, columnCount)
        let totalSpacing = CGFloat(cols - 1) * spacing
        return max(1, (gridWidth - totalSpacing) / CGFloat(cols))
    }

    public var stride: CGFloat {
        cellSide + spacing
    }

    /// O(1) 计算 `"photoGridSpace"` 中某点命中的资产索引
    public func index(at point: CGPoint, itemCount: Int) -> Int? {
        guard itemCount > 0, columnCount > 0 else { return nil }
        let dx = point.x - gridOrigin.x
        let dy = point.y - gridOrigin.y
        guard dx >= 0, dy >= 0, dx <= gridWidth else { return nil }

        let s = stride
        let col = Int(floor(dx / s))
        let row = Int(floor(dy / s))
        guard col >= 0, col < columnCount, row >= 0 else { return nil }

        // 落在单元格间距缝隙中时不误判命中单元格
        let localX = dx - CGFloat(col) * s
        let localY = dy - CGFloat(row) * s
        guard localX <= cellSide, localY <= cellSide else { return nil }

        let idx = row * columnCount + col
        return idx < itemCount ? idx : nil
    }

    /// O(K) 计算与框选矩形相交的全部资产索引范围（K = 实际落入选框内的单元格数）
    public func indices(intersecting box: CGRect, itemCount: Int) -> [Int] {
        guard itemCount > 0, columnCount > 0, box.width > 0 || box.height > 0 else { return [] }
        let s = stride
        let side = cellSide
        let maxRow = (itemCount - 1) / columnCount

        let minCol = max(0, Int(floor((box.minX - gridOrigin.x) / s)))
        let maxCol = min(columnCount - 1, Int(floor((box.maxX - gridOrigin.x) / s)))
        let minRow = max(0, Int(floor((box.minY - gridOrigin.y) / s)))
        let maxRowClamped = min(maxRow, Int(floor((box.maxY - gridOrigin.y) / s)))

        guard minCol <= maxCol, minRow <= maxRowClamped else { return [] }

        var result: [Int] = []
        result.reserveCapacity((maxRowClamped - minRow + 1) * (maxCol - minCol + 1))

        for row in minRow...maxRowClamped {
            let cellTop = gridOrigin.y + CGFloat(row) * s
            if cellTop + side < box.minY || cellTop > box.maxY { continue }
            let rowBase = row * columnCount
            for col in minCol...maxCol {
                let idx = rowBase + col
                guard idx < itemCount else { break }
                let cellLeft = gridOrigin.x + CGFloat(col) * s
                if cellLeft + side < box.minX || cellLeft > box.maxX { continue }
                result.append(idx)
            }
        }
        return result
    }
}
