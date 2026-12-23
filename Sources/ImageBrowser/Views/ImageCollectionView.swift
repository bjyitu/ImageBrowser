import AppKit
import Combine
import SwiftUI

/// 自定义双击识别；单击选中、拖拽等交互仍交由 `NSCollectionView` 自己处理。
final class ImageCollectionView: NSCollectionView {
    var onItemDoubleClick: ((IndexPath) -> Void)?

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let clickedIndexPath = event.clickCount == 2 ? indexPathForItem(at: point) : nil
        super.mouseDown(with: event)
        if let clickedIndexPath {
            onItemDoubleClick?(clickedIndexPath)
        }
    }
}

/// SwiftUI 外壳中的列表区域。列表本身是真正的 AppKit `NSCollectionView`：
/// 数据源负责提供可复用的 item，delegate 负责选中事件，布局由
/// `JustifiedCollectionViewLayout` 计算。
struct ImageCollectionViewRepresentable: NSViewRepresentable {
    @ObservedObject var appState: AppState
    let browserWindowState: BrowserWindowState

    func makeCoordinator() -> Coordinator {
        Coordinator(appState: appState, browserWindowState: browserWindowState)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = JustifiedCollectionViewLayout()
        let collectionView = ImageCollectionView(frame: .zero)
        collectionView.collectionViewLayout = layout
        collectionView.dataSource = context.coordinator
        collectionView.delegate = context.coordinator
        collectionView.isSelectable = true
        collectionView.allowsEmptySelection = true
        collectionView.allowsMultipleSelection = false
        collectionView.backgroundColors = [.clear]
        collectionView.autoresizingMask = [.width]
        collectionView.register(
            ThumbnailCollectionViewItem.self,
            forItemWithIdentifier: ThumbnailCollectionViewItem.reuseIdentifier
        )
        collectionView.setDraggingSourceOperationMask(.copy, forLocal: false)
        collectionView.onItemDoubleClick = { [weak coordinator = context.coordinator] indexPath in
            guard let coordinator, coordinator.images.indices.contains(indexPath.item) else { return }
            NotificationManager.shared.openDetailWindow(with: coordinator.images[indexPath.item])
        }

        let scrollView = NSScrollView(frame: .zero)
        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentView.drawsBackground = false

        context.coordinator.attach(collectionView: collectionView)
        context.coordinator.update(appState: appState, browserWindowState: browserWindowState)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.update(appState: appState, browserWindowState: browserWindowState)
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.dismantle()
    }

    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        private var browserWindowState: BrowserWindowState
        private weak var collectionView: ImageCollectionView?
        private(set) var images: [ImageItem] = []
        private var lastIDs: [UUID] = []
        private var lastSizes: [CGSize] = []
        private var cancellables = Set<AnyCancellable>()
        private var isRestoringSelection = false
        private var isSelectionSyncScheduled = false

        init(appState: AppState, browserWindowState: BrowserWindowState) {
            self.browserWindowState = browserWindowState
            super.init()

            browserWindowState.$selectedImageID
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.scheduleSelectionSync()
                }
                .store(in: &cancellables)

            NotificationManager.shared.publisher(for: .scrollToTop)
                .sink { [weak self] _ in
                    self?.scrollToTop()
                }
                .store(in: &cancellables)
        }

        func attach(collectionView: ImageCollectionView) {
            self.collectionView = collectionView
        }

        func update(appState: AppState, browserWindowState: BrowserWindowState) {
            self.browserWindowState = browserWindowState
            applyImages(appState.images)
        }

        func dismantle() {
            cancellables.removeAll()
            collectionView?.dataSource = nil
            collectionView?.delegate = nil
            collectionView?.onItemDoubleClick = nil
            collectionView = nil
        }

        private func applyImages(_ newImages: [ImageItem]) {
            guard let collectionView,
                  let layout = collectionView.collectionViewLayout as? JustifiedCollectionViewLayout else {
                return
            }

            let ids = newImages.map(\.id)
            let sizes = newImages.map(\.size)
            if ids != lastIDs || sizes != lastSizes {
                images = newImages
                lastIDs = ids
                lastSizes = sizes
                layout.itemSizes = sizes
                collectionView.reloadData()
            }
            applySelectionFromState(scroll: false)
        }

        private func scheduleSelectionSync() {
            guard !isSelectionSyncScheduled else { return }
            isSelectionSyncScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isSelectionSyncScheduled = false
                self.applySelectionFromState(scroll: true)
            }
        }

        private func applySelectionFromState(scroll: Bool) {
            guard let collectionView else { return }
            let target = indexPathForSelectedImage()
            let desiredSelection = target.map { Set([$0]) } ?? []

            isRestoringSelection = true
            if collectionView.selectionIndexPaths != desiredSelection {
                collectionView.selectionIndexPaths = desiredSelection
            }
            isRestoringSelection = false

            if scroll, let target {
                collectionView.scrollToItems(at: [target], scrollPosition: .centeredVertically)
            }
        }

        private func indexPathForSelectedImage() -> IndexPath? {
            guard let selectedID = browserWindowState.selectedImageID,
                  let index = images.firstIndex(where: { $0.id == selectedID }) else {
                return nil
            }
            return IndexPath(item: index, section: 0)
        }

        private func scrollToTop() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let collectionView = self.collectionView else { return }
                let topIndexPath = IndexPath(item: 0, section: 0)
                if !self.images.isEmpty, collectionView.numberOfItems(inSection: 0) > 0 {
                    collectionView.scrollToItems(at: [topIndexPath], scrollPosition: .top)
                } else if let clipView = collectionView.enclosingScrollView?.contentView {
                    clipView.scroll(to: .zero)
                    collectionView.enclosingScrollView?.reflectScrolledClipView(clipView)
                }
            }
        }

        // MARK: - NSCollectionViewDataSource

        func numberOfSections(in collectionView: NSCollectionView) -> Int {
            1
        }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            images.count
        }

        func collectionView(
            _ collectionView: NSCollectionView,
            itemForRepresentedObjectAt indexPath: IndexPath
        ) -> NSCollectionViewItem {
            let item = collectionView.makeItem(
                withIdentifier: ThumbnailCollectionViewItem.reuseIdentifier,
                for: indexPath
            )
            guard let thumbnailItem = item as? ThumbnailCollectionViewItem else { return item }
            thumbnailItem.configure(with: images[indexPath.item])
            return thumbnailItem
        }

        func collectionView(
            _ collectionView: NSCollectionView,
            pasteboardWriterForItemAt indexPath: IndexPath
        ) -> NSPasteboardWriting? {
            guard images.indices.contains(indexPath.item) else { return nil }
            return images[indexPath.item].url as NSURL
        }

        // MARK: - NSCollectionViewDelegate

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            guard !isRestoringSelection,
                  let indexPath = indexPaths.first,
                  images.indices.contains(indexPath.item) else { return }
            let imageItem = images[indexPath.item]
            guard browserWindowState.selectedImageID != imageItem.id else { return }
            browserWindowState.select(imageItem)
        }

        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
            guard !isRestoringSelection, collectionView.selectionIndexPaths.isEmpty else { return }
            browserWindowState.select(nil)
        }
    }
}
