import Foundation
import ImageIO
import CoreGraphics

/// 只读取图片文件头中的像素尺寸。
///
/// 这件事与“建立文件列表”分开：列表排序只依赖名称、创建时间和目录层级，
/// 像素尺寸只需要在某一批图片上屏前补齐。这样 2 万张目录不必等 2 万个
/// `CGImageSource` 调用全部结束才显示第一批图片。
enum ImageDimensionsLoader {
    static func readPixelSize(at url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight as String] as? CGFloat,
              width.isFinite, height.isFinite, width > 0, height > 0
        else { return nil }
        return CGSize(width: width, height: height)
    }

    /// 以固定并发读取多个 URL 的像素尺寸，结果与输入下标一一对应。
    /// 读取失败或目录被取消时对应位置为 nil。
    static func loadSizes(for urls: [URL], maxConcurrent: Int = 8) async -> [CGSize?] {
        guard !urls.isEmpty else { return [] }
        let limit = max(1, min(maxConcurrent, urls.count))

        return await withTaskGroup(of: (Int, CGSize?).self) { group in
            var results = [CGSize?](repeating: nil, count: urls.count)
            var iterator = urls.enumerated().makeIterator()

            for _ in 0..<limit {
                guard let (index, url) = iterator.next() else { break }
                group.addTask {
                    let size = autoreleasepool { Self.readPixelSize(at: url) }
                    return (index, size)
                }
            }

            for await (index, size) in group {
                results[index] = size
                // 已取消的旧批次不再启动新读取，但仍等待已经在飞的少量任务结束。
                guard !Task.isCancelled, let (nextIndex, nextURL) = iterator.next() else { continue }
                group.addTask {
                    let nextSize = autoreleasepool { Self.readPixelSize(at: nextURL) }
                    return (nextIndex, nextSize)
                }
            }
            return results
        }
    }
}
