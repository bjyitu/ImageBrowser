import Foundation
import SwiftUI

class ImageItem: Identifiable, ObservableObject, Equatable {
    let id = UUID()
    let url: URL
    let name: String
    @Published var thumbnailData: Data? // 使用Data存储缩略图数据
    /// 列表选中状态。
    ///
    /// 只由 `BrowserWindowState.select(_:)` 修改。它保留给键盘操作与详情页导航读取；
    /// `NSCollectionView` 的选中外观由 collection view item 自己管理。
    @Published private(set) var isSelected = false
    /// 图片像素尺寸，用来计算列表宽高比、缩略图目标尺寸和详情窗口大小。
    ///
    /// 创建列表时先放 1×1 占位，由 ViewModel 在某一批上屏前通过
    /// `setPixelSize(_:)` 补齐。**不要把 ImageIO 读取放回 init**：那会让
    /// 20k 张目录的完整索引等待所有图片文件头读完后才能显示第一批。
    private(set) var size: CGSize
    private(set) var isPixelSizeLoaded = false

    // MARK: - 排序所需的元数据（1010需求）

    /// 「创建时间」：文件本身被创建（Birth）的时间。用于同一目录内的文件排序。
    ///
    /// 这里**不再使用** `addedToDirectoryDate`：它的语义是"加入此目录的时间"，
    /// 一旦文件被批量复制 / 移动，整批条目的该值会被重置到操作发生的时刻，
    /// 从而把真实的生成先后抹平。实测 `/output/2025-12-25`（5925 张图片）时，
    /// 最新的一批 24 个文件的 `addedToDirectoryDate` 都落在同一秒（2026-10-24
    /// 16:40:48），排序只能再退回名称；而它们的 `creationDate` 从 16:16 一直
    /// 递增到 16:39——只有后者能反映"后生成的文件排在前面"这一需求。
    /// 该目录中最新创建的 `1075013028769785_00001_.png` 正是被这批同一秒的
    /// 添加时间挤到了第 24 位。
    ///
    /// 兜底链：`creationDate → addedToDirectoryDate → contentModificationDate`。
    /// 后两者仅在创建时间缺失的卷上兜底，保证排序仍然确定。
    let createdAt: Date

    /// 相对**加载根目录**的路径分量，用于实现目录树分组排序。
    ///
    /// 例：根目录为 `/photos`，则 `/photos/2023/a.jpg` → `["2023"]`；
    /// `/photos/a.jpg` → `[]`（根目录下的图片）。
    ///
    /// 之所以在创建时就算好并缓存，是为了让排序变成纯内存比较（不依赖根目录、
    /// 不碰磁盘），从而支持"切换排序不重新扫盘"。
    let relativeDirectory: [String]

    /// 每一层祖先目录**自身**的「创建时间」，与 `relativeDirectory` 一一对应。
    ///
    /// 例：`/photos/2023/summer/a.jpg` → `[<2023 的创建时间>, <summer 的创建时间>]`。
    ///
    /// 用途：让"按时间"排序时**目录块本身也按目录创建时间新→旧**。不采用
    /// `addedToDirectoryDate`，因为它在某些文件系统上会随目录内容变化，删除旧目录里的
    /// 一张图片就可能让整个目录块跳到最新位置；创建时间则不随增删子文件改变。
    /// 目录时间由加载器一次性收集（按路径查表），避免每张图片重复 stat。
    let directoryCreatedDates: [Date]

    // 计算属性：从Data创建NSImage（仅在需要时创建）
    var thumbnail: NSImage? {
        guard let data = thumbnailData else { return nil }
        return NSImage(data: data)
    }

    /// - Parameters:
    ///   - url: 图片文件 URL
    ///   - rootURL: 本次加载的根目录。用于计算 `relativeDirectory`；
    ///     传 nil 时视为"无目录结构"（如 SwiftUI Preview）。
    ///   - directoryCreatedDates: 目录绝对路径 → 该目录自身的创建时间。
    ///     由 `ImageLoaderService` 在加载时统一收集后传入。
    ///   - relativePrefix: 虚拟根下的一级前缀（通常是所选目录的显示名）。
    ///     多个来源合并成一份列表时，靠它保证不同来源的目录不会在排序时混在一起。
    ///   - prefixDates: 与 `relativePrefix` 一一对应的目录创建时间。多来源合并时，
    ///     顶层所选目录也按创建时间参与“按时间”排序。
    ///   - createdAt: 可选的显式文件创建时间；正常加载传 nil，由 URL 资源值读取。
    init(
        url: URL,
        rootURL: URL? = nil,
        directoryCreatedDates: [String: Date] = [:],
        relativePrefix: [String] = [],
        prefixDates: [Date] = [],
        createdAt: Date? = nil
    ) {
        self.url = url
        self.name = url.lastPathComponent
        self.thumbnailData = nil
        self.size = CGSize(width: 1.0, height: 1.0) // 默认尺寸，避免除零错误
        self.createdAt = createdAt ?? Self.createdDate(of: url)

        let relative = Self.relativeDirectory(of: url, from: rootURL)
        self.relativeDirectory = relativePrefix + relative
        // 注意：真实目录时间必须用**未加前缀**的 relative 去查表，
        // 否则会按虚拟前缀拼出不存在的目录路径。
        let datesForPrefix = prefixDates.count == relativePrefix.count
            ? prefixDates
            : Array(repeating: Date.distantPast, count: relativePrefix.count)
        self.directoryCreatedDates = datesForPrefix + Self.resolveDirectoryDates(
            relativeDirectory: relative,
            rootURL: rootURL,
            lookup: directoryCreatedDates
        )
    }

    /// 写入独立读取到的像素尺寸。只在准备上屏该批图片时调用。
    func setPixelSize(_ newSize: CGSize) {
        guard newSize.width.isFinite, newSize.height.isFinite,
              newSize.width > 0, newSize.height > 0 else { return }
        self.size = newSize
        self.isPixelSizeLoaded = true
    }

    func setSelected(_ selected: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
    }

    // MARK: - 元数据读取

    /// 读取文件或目录的创建时间（Birth），缺失时回退到"加入目录时间"与修改时间。
    static func createdDate(of url: URL) -> Date {
        let keys: Set<URLResourceKey> = [
            .creationDateKey,
            .addedToDirectoryDateKey,
            .contentModificationDateKey
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else {
            return .distantPast
        }
        return values.creationDate
            ?? values.addedToDirectoryDate
            ?? values.contentModificationDate
            ?? .distantPast
    }

    /// 读取某个**目录**的创建时间，供目录块排序与 `directoryCreatedDates` 使用。
    ///
    /// 创建时间优先；仅在文件系统不提供创建时间时，才依次回退到加入父目录时间、
    /// 内容修改时间。删除目录内的文件不会改变目录的创建时间，因此旧目录不会
    /// 因为一次删除就跳到最新目录前面。
    static func directoryCreatedDate(of url: URL) -> Date {
        createdDate(of: url)
    }

    /// 计算相对根目录的路径分量（不含文件名本身）。
    private static func relativeDirectory(of url: URL, from rootURL: URL?) -> [String] {
        guard let rootURL = rootURL else { return [] }

        let rootComponents = rootURL.standardizedFileURL.pathComponents
        let fullComponents = url.standardizedFileURL.pathComponents

        // 必须确实位于根目录之下，否则退化为"无目录结构"，避免算出错误的层级
        guard fullComponents.count > rootComponents.count,
              Array(fullComponents.prefix(rootComponents.count)) == rootComponents else {
            return []
        }

        // 去掉根前缀，再去掉文件名本身
        return Array(fullComponents.dropFirst(rootComponents.count).dropLast())
    }

    /// 逐级拼出祖先目录路径，并从查表取出各自的创建时间。
    /// 查不到时用 `.distantPast`，由比较器回退到名称比较，保证排序仍然确定。
    private static func resolveDirectoryDates(
        relativeDirectory: [String],
        rootURL: URL?,
        lookup: [String: Date]
    ) -> [Date] {
        guard let rootURL = rootURL, !relativeDirectory.isEmpty else { return [] }

        var directoryURL = rootURL.standardizedFileURL
        var dates: [Date] = []
        dates.reserveCapacity(relativeDirectory.count)

        for component in relativeDirectory {
            directoryURL.appendPathComponent(component)
            dates.append(lookup[directoryURL.standardizedFileURL.path] ?? .distantPast)
        }
        return dates
    }

    static func == (lhs: ImageItem, rhs: ImageItem) -> Bool {
        return lhs.id == rhs.id
    }
}
