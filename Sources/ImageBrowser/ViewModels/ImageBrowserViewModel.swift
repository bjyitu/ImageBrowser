import Foundation
import SwiftUI
import ImageIO
import AppKit
import Combine

class ImageBrowserViewModel: ObservableObject {
    // 直接使用共享的图片数组，不再维护本地副本
    // P0-1 修复：这里只是对 AppState.shared.images 的**只读**转发，供 SwiftUI 在
    // 主线程渲染使用；所有写入一律走 AppState 的主线程写入接口（见下）。
    var images: [ImageItem] { AppState.shared.images }

    /// 本轮加载使用的来源集合。用于判断“重开同一组来源”时能否复用已有 `ImageItem`。
    /// 只在主线程读写。
    private var loadedURLs: [URL] = []
    @Published var isLoading = false
    @Published var errorMessage: String?

    // 说明：缩略图任务**不做取消跟踪**。
    //
    // `loadThumbnail` 内部没有任何取消检查，而 ImageIO 的缩略图生成一旦开始也无法
    // 中途打断——"取消"只会让任务白跑一半，并不会真正省下工作。
    // 旧代码里那个 `thumbnailLoadingTasks` 字典从来没有任何地方写入过
    //（只被 `cancel()` + `removeAll()`），是一处死代码，已随本次修复移除。
    // 切目录时旧目录的缩略图任务会自然跑完，不影响正确性。
    var cancellables = Set<AnyCancellable>()

    // 分批加载相关属性
    private var allImageItems: [ImageItem] = []
    private var batchSize = 1000 // 原来每批加载200张图片,maxConcurrentTasks在下面定义的纯程数量16
    private var currentBatchIndex = 0
    private var isBatchLoading = false
    private var batchLoadingTask: Task<Void, Never>?

    /// 整轮扫描的代号。每次 `loadImages` / `refresh` 开始时自增。
    ///
    /// **为什么需要它**：后台扫描是并发的，而且大目录（父目录）比小目录（子目录）
    /// 慢得多。先加载 `/img`、加载途中再打开 `/img/Cartoon` 时，常见顺序是
    /// "子目录先完成、父目录后完成"。旧代码的父目录完成回调不核对代号，会把
    /// `allImageItems` 覆盖回父目录列表，而正在跑的**子目录**分批任务会继续从
    /// 父目录列表的当前下标往后 append：
    ///
    /// - 列表前半段是子目录内容（已含整个 `20261017_160412` 块）；
    /// - 后半段又从父目录列表里取到同一批文件 → 同一 URL 出现两遍。
    ///
    /// 有了代号后，过期的完成回调直接丢弃，既不会覆盖 `allImageItems`，
    /// 也不会把旧目录的内容混进新目录。
    private var loadGeneration = 0

    init() {
        // 1010需求：排序方式变更时，只对内存中的列表重排，不重新扫描目录。
        // `dropFirst()` 用于跳过订阅瞬间立即发出的当前值（那是初始状态，不需要重排）。
        AppState.shared.$sortType
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sortType in
                self?.resort(by: sortType)
            }
            .store(in: &cancellables)
    }

    /// 载入一组来源（目录或单独的图片文件）。
    ///
    /// - 同一集合的重复触发直接忽略（打开目录时 `.onChange` 与 `.reloadImages`
    ///   两条通道可能同时到达）。
    /// - 集合未变时复用已有 `ImageItem`：跳过重新读文件头，并保住已生成的缩略图。
    /// - 集合变了则**不复用**：旧 item 上的虚拟根前缀可能已经不对。
    func loadImages(from urls: [URL]) {
        guard !urls.isEmpty else { return }

        if isLoading && loadedURLs == urls {
            print("Skip duplicate load (already loading): \(urls.map { $0.lastPathComponent })")
            return
        }

        isLoading = true
        errorMessage = nil

        // 本轮的代号：启动后台扫描前取，完成时核对。比本方法更晚开始的加载会把它顶掉。
        loadGeneration += 1
        let generation = loadGeneration

        // 判断必须在覆盖 `loadedURLs` 之前完成。
        //
        // 第二个条件覆盖单图路径：`AppDelegate.openImageFile` 会直接把父目录的完整列表
        // 写进 `AppState.images`，并把 `openURLs` 设成 `[父目录]`。此时 ViewModel 的
        // `loadedURLs` 还是空的/旧的，但列表内容已经对应当前来源，复用这些 item
        // 可以保住它们的 UUID，避免详情页的前后导航在重载后找不到当前图片。
        let isSameSelection = Set(loadedURLs) == Set(urls)
            || (Set(AppState.shared.openURLs) == Set(urls) && !AppState.shared.images.isEmpty)
        let reusableItems = isSameSelection ? AppState.shared.images : []

        loadedURLs = urls

        // 取消正在进行的分批任务（缩略图任务不跟踪、也不取消，理由见属性声明处）
        batchLoadingTask?.cancel()
        // 新扫描可能持续数百毫秒；立刻作废旧批次，不能等新列表返回后才让旧任务失效，
        // 否则旧任务可能在扫描期间清掉本轮 loading 或结束分批状态。
        batchGeneration += 1

        // 重置分批加载状态
        allImageItems = []
        currentBatchIndex = 0
        isBatchLoading = false

        // 新一轮加载：清空标题栏的载入进度（此时总量尚未确定）
        AppState.shared.resetLoadProgress()

        // 先清空当前图片列表，确保UI立即更新
        AppState.shared.setImages([])

        // 排序方式在主线程读取后带进后台（P0-1 约定 AppState 只在主线程访问）
        let requestedSortType = AppState.shared.sortType

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            let imageItems = ImageLoaderService.shared.loadImages(
                from: urls,
                shouldReuseItems: true,
                sortType: requestedSortType,
                reusableItems: reusableItems
            )

            DispatchQueue.main.async {
                // 过期结果直接丢弃：期间用户可能已经打开了别的来源。
                guard generation == self.loadGeneration else { return }

                // 以**当前**排序方式为准——加载期间用户可能已经切换过排序。
                let currentSortType = AppState.shared.sortType
                let sortedItems = currentSortType == requestedSortType
                    ? imageItems
                    : ImageSorter.sort(imageItems, by: currentSortType)
                // 文件列表已经排好，但像素尺寸尚未读取。`presentItems` 只启动
                // 分批任务；第一批要先补齐尺寸才会写入 AppState，因此这里不能
                // 提前把 isLoading 置 false，否则会闪出“没有找到图片”的空态。
                self.presentItems(sortedItems)
            }
        }
    }

    /// 重新载入当前来源集合（`.reloadImages` 用）。
    ///
    /// 单图打开时列表由 `AppDelegate` 直接写入，`loadedURLs` 可能为空，
    /// 此时回退到 `AppState.openURLs`（那里存的是图片所在目录）。
    func reloadCurrent() {
        let urls = loadedURLs.isEmpty ? AppState.shared.openURLs : loadedURLs
        guard !urls.isEmpty else { return }
        loadImages(from: urls)
    }

    /// 仅改变排序方式：对已加载的完整列表在内存里重排，**不重新扫描磁盘**（1010需求）。
    ///
    /// 缩略图已挂在各个 `ImageItem.thumbnailData` 上，因此重排后不会重新解码，
    /// 画面能很快补齐。
    private func resort(by sortType: ImageSortType) {
        // 还没有加载完成时无需处理：
        // `loadImages` 的完成回调会以"当时的 AppState.sortType"为准重新排好。
        guard !allImageItems.isEmpty else { return }
        // 分批装填完成后，`AppState.images` 已是当前完整列表（包含删除结果），
        // 先用它校准排序数据源，避免用旧的 `allImageItems` 把已删除图片重新带回列表。
        // 装填中 `AppState.images` 只是前缀，不能用于覆盖完整列表。
        if !isBatchLoading {
            allImageItems = AppState.shared.images
        }
        presentItems(ImageSorter.sort(allImageItems, by: sortType))
    }

    /// 重新载入当前来源集合，用于拾取目录内**新增 / 删除**的图片（`r` 快捷键）。
    ///
    /// 与 `loadImages` 的关键区别：**全程不清空当前列表**。
    /// - 扫描期间旧列表继续显示，不会闪一帧空态；
    /// - 滚动位置与选中态保持不变（扫完后若某张图仍在，其 `ImageItem` 因复用而保持同一个 `id`）；
    /// - 复用已有 `ImageItem`，未变动的文件不重读文件头、已生成的缩略图也保留。
    ///
    /// 之所以不复用 `loadImages`：它开头就会 `setImages([])`，那是为"切换来源"准备的
    /// 语义；原地刷新时那样做会白白闪一下，并丢掉当前浏览位置。
    func refresh() {
        let urls = loadedURLs.isEmpty ? AppState.shared.openURLs : loadedURLs
        guard !urls.isEmpty else { return }
        // 只挡"另一次扫描"，不挡"分批装填"。
        // 大目录的装填（含全部缩略图）可能持续很久，若把它也算作忙碌，
        // `r` 会在这段时间里完全失效；而重入装填本身是安全的——
        // `presentItems` 会取消旧的分批任务，代号核对会拦住过期任务写入。
        guard !isLoading else { return }

        // P0-1 线程契约：快照与排序方式都在主线程取好后带进后台
        let isSameSelection = Set(loadedURLs) == Set(urls)
            || (Set(AppState.shared.openURLs) == Set(urls) && !AppState.shared.images.isEmpty)
        let reusableItems = isSameSelection ? AppState.shared.images : []
        let requestedSortType = AppState.shared.sortType

        loadedURLs = urls
        isLoading = true
        loadGeneration += 1
        let generation = loadGeneration

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            let imageItems = ImageLoaderService.shared.loadImages(
                from: urls,
                shouldReuseItems: true,
                sortType: requestedSortType,
                reusableItems: reusableItems
            )

            DispatchQueue.main.async {
                // 过期结果丢弃：期间可能已经切换到别的来源
                guard generation == self.loadGeneration else { return }
                self.isLoading = false
                // 与 loadImages 的收尾同口径：以**当前**排序方式为准
                let currentSortType = AppState.shared.sortType
                let items = currentSortType == requestedSortType
                    ? imageItems
                    : ImageSorter.sort(imageItems, by: currentSortType)
                self.presentItems(items)
            }
        }
    }

    /// 用一份**完整列表**刷新展示：保留完整排序结果，交由分批任务逐批上屏。
    ///
    /// 为什么不直接 `setImages(完整列表)`：大目录一次性上屏会在单帧里重建上万个视图；
    /// 分批推进则保持与首次加载相同的节奏。
    ///
    /// ⚠️ 关键：这里**不**同步把第一批写入 `AppState.images`。列表服务返回的
    /// `ImageItem` 只有 1×1 的占位尺寸，必须由分批任务先读取这批图片的真实尺寸，
    /// 再整体替换列表。否则布局会按 1×1 计算，且不会随尺寸读取而重新排版。
    private func presentItems(_ items: [ImageItem]) {
        allImageItems = items

        // 取消进行中的分批任务，从头重新展示（缩略图任务不跟踪、也不取消）
        batchLoadingTask?.cancel()

        guard !items.isEmpty else {
            batchGeneration += 1
            currentBatchIndex = 0
            isBatchLoading = false
            isLoading = false
            AppState.shared.setImages([])
            AppState.shared.endBatchFilling()
            return
        }

        let firstBatchEnd = min(batchSize, items.count)
        let firstBatch = Array(items[0..<firstBatchEnd])
        currentBatchIndex = firstBatchEnd
        isBatchLoading = false
        startBatchLoading(initialBatch: firstBatch)
    }

    /// 启动分批装载。
    ///
    /// - Parameter initialBatch: 已经从 `allImageItems` 取出、等待补尺寸后上屏的第一批。
    ///   它尚未写入 `AppState.images`；分批任务会先补尺寸，再整体替换列表。
    private func startBatchLoading(initialBatch: [ImageItem] = []) {
        guard !isBatchLoading else { return }

        isBatchLoading = true
        batchGeneration += 1
        let generation = batchGeneration

        // 记录本轮开始时列表的版本号（见 `AppState.imagesRevision`）。
        // 若中途列表被**整体替换**（Finder 打开图片等外部路径），旧任务必须停手。
        batchImagesRevision = AppState.shared.imagesRevision

        // 标题栏：总量已确定（= 完整列表长度），开始逐批推进。
        // 这里写的是 `allImageItems.count` 而不是 `AppState.images.count`——
        // 后者此时只装了前几批，正是要避免把它当成"总量"显示出来。
        AppState.shared.beginBatchFilling(total: allImageItems.count)

        batchLoadingTask = Task {
            await loadImagesInBatches(generation: generation, initialBatch: initialBatch)
        }
    }

    /// 分批装载的「代号」。
    ///
    /// **为什么需要它**：`Task.cancel()` 是**协作式**的——旧任务如果正卡在
    /// `loadThumbnailsAsync` 里，取消不会立刻生效；而循环末尾的
    /// `try? await Task.sleep(...)` 又会把 `CancellationError` 吞掉、继续下一轮。
    /// 于是切换排序（或重新加载）时，旧任务会与新的分批任务**并发**运行：
    /// 两者共用 `currentBatchIndex`，又都往 `AppState.images` 里 append，
    /// 结果列表出现**重复图片**——正是 SwiftUI 报的
    /// "the ID ... occurs multiple times within the collection"。
    ///
    /// 现在每次重新分批都自增代号，旧任务在读写任何共享状态前先核对代号，
    /// 过期就立刻退出、不再写入。
    private var batchGeneration = 0

    /// 本轮分批任务启动时 `AppState.imagesRevision` 的值。
    ///
    /// 与 `batchGeneration` 互补：
    /// - `batchGeneration` 挡的是"本 ViewModel 自己又开了一轮"；
    /// - `imagesRevision` 挡的是"列表被别处整体替换"（`setImages` 不经过本 ViewModel）。
    /// 少了后者时，完整列表先上屏、旧任务再从第 0 批 append，就会出现重复内容。
    private var batchImagesRevision = 0

    private func loadImagesInBatches(generation: Int, initialBatch: [ImageItem]) async {
        // 第一批：先补像素尺寸，再**整体替换**列表。这个 setImages 会改变
        // imagesRevision，因此提交后要立刻把本轮的基准版本号更新为新值。
        if !initialBatch.isEmpty {
            let canContinue = await MainActor.run {
                generation == self.batchGeneration &&
                AppState.shared.imagesRevision == self.batchImagesRevision
            }
            guard canContinue else { return }

            await loadPixelSizesAsync(for: initialBatch)

            let committed = await MainActor.run { () -> Bool in
                guard generation == self.batchGeneration,
                      AppState.shared.imagesRevision == self.batchImagesRevision else { return false }
                AppState.shared.setImages(initialBatch)
                self.batchImagesRevision = AppState.shared.imagesRevision
                self.isLoading = false
                return true
            }
            guard committed else { return }

            await loadThumbnailsAsync(for: initialBatch)
        }

        while true {
            // 所有可变状态（currentBatchIndex / allImageItems / batchGeneration）
            // 都收在主线程读写，避免与 resort / loadImages 竞争。
            let batchItems: [ImageItem]? = await MainActor.run {
                guard generation == self.batchGeneration,
                      AppState.shared.imagesRevision == self.batchImagesRevision else { return nil }
                guard self.currentBatchIndex < self.allImageItems.count else { return nil }

                let startIndex = self.currentBatchIndex
                let endIndex = min(startIndex + self.batchSize, self.allImageItems.count)
                let items = Array(self.allImageItems[startIndex..<endIndex])
                self.currentBatchIndex = endIndex
                return items
            }

            // 取不到批次 = 已过期或已装载完，直接退出，不写任何共享状态
            guard let batchItems = batchItems, !batchItems.isEmpty else { break }

            // 当前批次的像素尺寸必须在上屏前完成，否则布局会按 1×1 算。
            await loadPixelSizesAsync(for: batchItems)

            // 更新当前显示的图片列表
            // P0-1 修复：分批加载在 Task 中推进，必须切回主线程后再写入，
            // 避免与后台加载 / 删除回调竞争同一个数组。
            // 代号核对是第二道防线：即便状态读取之后才被顶替，也不会重复写入。
            let appended = await MainActor.run { () -> Bool in
                guard generation == self.batchGeneration,
                      AppState.shared.imagesRevision == self.batchImagesRevision else { return false }
                AppState.shared.appendImages(batchItems)
                return true
            }
            guard appended else { break }

            // 异步加载当前批次的缩略图
            await loadThumbnailsAsync(for: batchItems)

            // 短暂延迟，避免过于密集的UI更新
            try? await Task.sleep(nanoseconds: 50_000_000) // 50ms
        }

        await MainActor.run {
            // 只有仍然是"当代"的任务才能清标记：
            // 若已被新任务顶替，清了会把新任务的标记误清掉。
            guard generation == self.batchGeneration else { return }
            self.isBatchLoading = false
            // 标题栏：装填结束，退回只显示总量
            AppState.shared.endBatchFilling()
        }
    }

    /// 为即将上屏的一批图片补齐像素尺寸。
    ///
    /// 只处理尚未读取尺寸的对象：刷新时复用的 `ImageItem` 会保留原尺寸，
    /// 不会因为再次排序而重复打开文件头。读取与写回分开做：
    /// `setPixelSize` 在主线程执行，避免和 SwiftUI 读取 `size` 竞争。
    private func loadPixelSizesAsync(for imageItems: [ImageItem]) async {
        guard !Task.isCancelled else { return }

        // 连“是否已读取”的检查也放到主线程，避免后台读取一个正被展示的
        // ImageItem 的可变标志；离开主线程后只传 URL，不传对象。
        let missing: [(index: Int, url: URL)] = await MainActor.run {
            imageItems.enumerated().compactMap { index, item in
                item.isPixelSizeLoaded ? nil : (index, item.url)
            }
        }
        guard !missing.isEmpty else { return }

        // 8 路 : 当前机器上已到吞吐平台；再高不会更快，且会与缩略图任务争 I/O。
        let sizes = await ImageDimensionsLoader.loadSizes(
            for: missing.map(\.url),
            maxConcurrent: 8
        )
        guard !Task.isCancelled else { return }

        await MainActor.run {
            for (offset, entry) in missing.enumerated() {
                if let size = sizes[offset] {
                    imageItems[entry.index].setPixelSize(size)
                }
            }
        }
    }

    private func loadThumbnailsAsync(for imageItems: [ImageItem]) async {
        // 简化：直接并发加载缩略图，限制并发数量
        await withTaskGroup(of: Void.self) { group in
            var activeTasks = 0
            let maxConcurrentTasks = 16 //同时并发次数,原为10

            for imageItem in imageItems {
                // 限制并发任务数量，避免内存爆炸
                while activeTasks >= maxConcurrentTasks {
                    await group.next()
                    activeTasks -= 1
                }

                activeTasks += 1
                group.addTask {
                    await self.loadThumbnail(for: imageItem)
                }
            }
        }
    }

    private func loadThumbnail(for imageItem: ImageItem) async {
        // 检查是否已经有缩略图数据
        if imageItem.thumbnailData != nil { return }

        do {
            // 获取图片原始尺寸以计算最佳缩图尺寸
            // let originalSize = try await getImageSize(from: imageItem.url)
            let originalSize = imageItem.size

            // 根据图片宽高比和布局需求动态计算缩图尺寸
            let maxPixelSize = calculateOptimalThumbnailSize(originalSize: originalSize)

            // 使用ImageIO框架高效生成缩略图数据
            let thumbnailData = try await generateThumbnailData(from: imageItem.url, maxPixelSize: maxPixelSize)

            // 在主线程更新缩略图数据
            await MainActor.run {
                imageItem.thumbnailData = thumbnailData
            }
        } catch {
            // 如果生成缩略图失败，使用默认尺寸
            do {
                let thumbnailData = try await generateThumbnailData(from: imageItem.url, maxPixelSize: 300)
                await MainActor.run {
                    imageItem.thumbnailData = thumbnailData
                }
            } catch {
                // 如果生成缩略图失败，不设置任何数据，由View处理占位符显示
                print("缩略图加载失败: \(imageItem.name)")
            }
        }
    }

    /// 使用ImageIO框架高效生成缩略图数据
    private func generateThumbnailData(from url: URL, maxPixelSize: CGFloat) async throws -> Data {
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                    continuation.resume(throwing: NSError(domain: "ImageBrowser", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建图片源"]))
                    return
                }

                // 简化选项：只使用必要的参数
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
                ]

                if let cgThumbnail = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary) {
                    let bitmapRep = NSBitmapImageRep(cgImage: cgThumbnail)
                    if let data = bitmapRep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(throwing: NSError(domain: "ImageBrowser", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法转换缩略图为数据"]))
                    }
                } else {
                    continuation.resume(throwing: NSError(domain: "ImageBrowser", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法生成缩略图"]))
                }
            }
        }
    }

    /// 根据图片宽高比和布局需求计算最佳缩图尺寸
    private func calculateOptimalThumbnailSize(originalSize: CGSize) -> CGFloat {
        let aspectRatio = originalSize.width / originalSize.height

        // 布局算法约束高度在240-320px范围
        // 根据宽高比动态调整缩图尺寸，减少缩放比例
        if aspectRatio > 1.5 { // 横向图片（宽高比大于1.5）
            // 横向图片：优先保证宽度，减少高度缩放
            return 480 // 适合布局高度240px (480×240)
        } else if aspectRatio < 0.67 { // 纵向图片（宽高比小于0.67）
            // 纵向图片：优先保证高度，减少宽度缩放
            return 320 // 适合布局宽度约214px (214×320)
        } else { // 接近方形的图片
            // 方形图片：使用中等尺寸
            return 350 // 适合布局尺寸约280-320px
        }
    }
}
