import CoreGraphics

/// 一行 justified 布局的结果。
struct JustifiedGridRow: Equatable {
    /// 本行在原始数组中的范围。
    let itemRange: Range<Int>
    /// 每个 item 在布局中的尺寸，宽高比与图片一致。
    let sizes: [CGSize]
    /// 含间距的总宽度。
    let totalWidth: CGFloat
}

/// 纯几何的 justified 网格计算器。
///
/// 不依赖 `ImageItem` 或 SwiftUI，可直接由 `NSCollectionViewLayout` 和单元测试使用。
/// 算法保留原项目的贪心策略：每行在 1...10 张图片中选填充率最高且不超过可用宽度的方案。
final class JustifiedLayoutCalculator {
    enum Metrics {
        static let minimumRowHeight: CGFloat = 240
        static let maximumRowHeight: CGFloat = 320
        static let targetHeight: CGFloat = 200
        static let spacing: CGFloat = 10
        static let maximumImagesPerRow = 10
    }

    func rows(for itemSizes: [CGSize], availableWidth: CGFloat) -> [JustifiedGridRow] {
        guard availableWidth > 0, !itemSizes.isEmpty else { return [] }

        var rows: [JustifiedGridRow] = []
        rows.reserveCapacity(max(1, itemSizes.count / 4))
        var startIndex = 0

        while startIndex < itemSizes.count {
            let row = greedyRow(
                itemSizes: itemSizes,
                startIndex: startIndex,
                availableWidth: availableWidth
            )
            rows.append(row)
            startIndex = row.itemRange.upperBound
        }
        return rows
    }

    private func greedyRow(
        itemSizes: [CGSize],
        startIndex: Int,
        availableWidth: CGFloat
    ) -> JustifiedGridRow {
        var bestRow: JustifiedGridRow?
        var bestScore: CGFloat = -1
        let remainingCount = itemSizes.count - startIndex
        let candidateCount = min(remainingCount, Metrics.maximumImagesPerRow)

        for count in 1...candidateCount {
            let candidate = justifiedRow(
                itemSizes: Array(itemSizes[startIndex..<(startIndex + count)]),
                startIndex: startIndex,
                availableWidth: availableWidth
            )
            let score = score(for: candidate, availableWidth: availableWidth)
            if score > bestScore {
                bestScore = score
                bestRow = candidate
            }
            if score >= 0.99 { break }
        }

        return bestRow ?? singleImageRow(
            size: itemSizes[startIndex],
            startIndex: startIndex,
            availableWidth: availableWidth
        )
    }

    private func score(for row: JustifiedGridRow, availableWidth: CGFloat) -> CGFloat {
        let fillRate = row.totalWidth / availableWidth
        guard fillRate <= 1 else { return -1 }
        return max(0, 1 - abs(fillRate - 0.99))
    }

    private func justifiedRow(
        itemSizes: [CGSize],
        startIndex: Int,
        availableWidth: CGFloat
    ) -> JustifiedGridRow {
        let spacing = Metrics.spacing
        let aspectRatios = itemSizes.map(Self.aspectRatio)
        let totalAspectRatio = aspectRatios.reduce(0, +)
        let imageBudget = availableWidth - spacing * CGFloat(itemSizes.count - 1)
        let idealHeight = max(0, imageBudget) / totalAspectRatio
        let rowHeight = min(
            Metrics.maximumRowHeight,
            max(Metrics.minimumRowHeight, idealHeight)
        )

        var sizes = aspectRatios.map { CGSize(width: rowHeight * $0, height: rowHeight) }
        var totalWidth = sizes.reduce(0) { $0 + $1.width }
            + spacing * CGFloat(itemSizes.count - 1)

        // 极高长宽比的图片在最小行高约束下仍可能超宽；此时必须等比缩小。
        if totalWidth > availableWidth, imageBudget > 0, totalWidth > spacing * CGFloat(itemSizes.count - 1) {
            // 间距不能参与缩放，否则缩完后会刚好超出预算。
            let scale = imageBudget / (totalWidth - spacing * CGFloat(itemSizes.count - 1))
            sizes = sizes.map { CGSize(width: $0.width * scale, height: $0.height * scale) }
            totalWidth = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(itemSizes.count - 1)
        }

        return JustifiedGridRow(
            itemRange: startIndex..<(startIndex + itemSizes.count),
            sizes: sizes,
            totalWidth: totalWidth
        )
    }

    private func singleImageRow(
        size: CGSize,
        startIndex: Int,
        availableWidth: CGFloat
    ) -> JustifiedGridRow {
        let aspectRatio = Self.aspectRatio(of: size)
        let widthAtTargetHeight = Metrics.targetHeight * aspectRatio
        let height = widthAtTargetHeight > availableWidth
            ? availableWidth / aspectRatio
            : Metrics.targetHeight
        let fittedSize = CGSize(width: max(1, height * aspectRatio), height: max(1, height))

        return JustifiedGridRow(
            itemRange: startIndex..<(startIndex + 1),
            sizes: [fittedSize],
            totalWidth: fittedSize.width
        )
    }

    private static func aspectRatio(of size: CGSize) -> CGFloat {
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return 1 }
        return size.width / size.height
    }
}
