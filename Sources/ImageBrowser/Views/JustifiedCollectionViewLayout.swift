import AppKit

/// 用 `NSCollectionViewLayout` 实现原项目的等高、变宽 justified 网格。
///
/// 布局只消费 `itemSizes`，不直接访问数据源； Coordinator 在列表内容或顺序变化时
/// 更新它，窗口宽度变化时由 `shouldInvalidateLayout(forBoundsChange:)` 触发布局重算。
final class JustifiedCollectionViewLayout: NSCollectionViewLayout {
    private let calculator = JustifiedLayoutCalculator()

    var itemSizes: [CGSize] = [] {
        didSet {
            guard itemSizes != oldValue else { return }
            invalidateLayout()
        }
    }

    let horizontalInset: CGFloat = 10
    let verticalInset: CGFloat = 10
    let rowSpacing: CGFloat = 10

    private var itemAttributes: [NSCollectionViewLayoutAttributes] = []
    private var contentHeight: CGFloat = 0
    private var preparedWidth: CGFloat = -1
    private var preparedSizes: [CGSize] = []

    override func prepare() {
        super.prepare()
        guard let collectionView else {
            resetLayout(width: 0)
            return
        }
        prepareLayout(width: collectionView.bounds.width)
    }

    /// 纯布局入口，供 `prepare()` 与单元测试共用。
    func prepareLayout(width: CGFloat) {
        guard width > 0 else {
            resetLayout(width: max(0, width))
            return
        }
        guard width != preparedWidth || itemSizes != preparedSizes else { return }
        preparedWidth = width
        preparedSizes = itemSizes

        let availableWidth = width - horizontalInset * 2
        guard availableWidth > 0 else {
            resetLayout(width: width)
            return
        }

        let rows = calculator.rows(for: itemSizes, availableWidth: availableWidth)
        var attributes: [NSCollectionViewLayoutAttributes] = []
        attributes.reserveCapacity(itemSizes.count)
        var y = verticalInset
        var rowHeight: CGFloat = 0

        for row in rows {
            var x = horizontalInset
            rowHeight = 0
            for (offset, size) in row.sizes.enumerated() {
                let indexPath = IndexPath(item: row.itemRange.lowerBound + offset, section: 0)
                let itemAttributes = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
                itemAttributes.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
                attributes.append(itemAttributes)
                x += size.width + rowSpacing
                rowHeight = max(rowHeight, size.height)
            }
            y += rowHeight + rowSpacing
        }

        itemAttributes = attributes
        contentHeight = rows.isEmpty ? 0 : y - rowSpacing + verticalInset
    }

    override var collectionViewContentSize: NSSize {
        NSSize(width: collectionView?.bounds.width ?? preparedWidth, height: contentHeight)
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard indexPath.section == 0, itemAttributes.indices.contains(indexPath.item) else { return nil }
        return itemAttributes[indexPath.item]
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        guard !itemAttributes.isEmpty else { return [] }

        // 属性按 y 递增；二分查找首个可能与 rect 相交的 item，避免每次滚动都遍历整份缓存。
        var lowerBound = 0
        var upperBound = itemAttributes.count
        while lowerBound < upperBound {
            let middle = (lowerBound + upperBound) / 2
            if itemAttributes[middle].frame.maxY < rect.minY {
                lowerBound = middle + 1
            } else {
                upperBound = middle
            }
        }

        var result: [NSCollectionViewLayoutAttributes] = []
        for index in lowerBound..<itemAttributes.count {
            let attributes = itemAttributes[index]
            guard attributes.frame.minY <= rect.maxY else { break }
            if attributes.frame.intersects(rect) {
                result.append(attributes)
            }
        }
        return result
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        abs(newBounds.width - preparedWidth) > 0.5
    }

    private func resetLayout(width: CGFloat) {
        preparedWidth = width
        preparedSizes = []
        itemAttributes = []
        contentHeight = 0
    }
}
