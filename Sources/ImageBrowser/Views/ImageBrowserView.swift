import SwiftUI
import AppKit
import Combine

struct ImageBrowserView: View {
    @StateObject private var viewModel = ImageBrowserViewModel()
    // 选中外观由 NSCollectionView 管理；根视图只负责窗口外壳、加载分支与排序控件。
    private let browserWindowState = AppState.shared.browserWindowState
    @ObservedObject private var appState = AppState.shared

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.isLoading {
                loadingView
            } else if let errorMessage = viewModel.errorMessage {
                errorView(message: errorMessage)
            } else if appState.images.isEmpty {
                emptyView
            } else {
                imageGridView
            }
        }
        .navigationTitle(appState.images.isEmpty ? "图片浏览器" : "共 \(appState.images.count) 张图片")
        // P1-14 修复：原先在这里 `.onChange(of: appState.images)` 发 `.updateBrowserWindowTitle`
        // 通知来刷新列表窗口标题。该通道已由 AppDelegate 直接订阅 `AppState.shared.$images`
        // 取代——单一数据源，不会再和删除路径重复触发。
        .frame(minWidth: 1200, minHeight: 700)
        // 1010需求：排序按钮，**只出现在列表页**，位于**左下角**（播放按钮在详情页的右下角，
        // 这里取其镜像位置）。
        //
        // 注意它挂在最外层 VStack 的 overlay 上，保持在滚动网格内容之外。
        // 若以后给网格内容添加离屏渲染或裁剪，排序控件也不受影响。
        .overlay(alignment: .bottomLeading) {
            // 1010需求：排序选择器，只出现在列表页，位于**左下角**（播放按钮在详情页的右下角，
            // 这里取其镜像位置）。三个按钮竖列，无弹层；外观参数见 SortModeSelector。
            SortModeSelector(sortType: $appState.sortType)
                .padding(.leading, 20)
                .padding(.bottom, 20)
        }
        // .edgesIgnoringSafeArea(.top) // 可以将列表向上提一点,但是移动窗口时会激活图片ondrag
        // 标题栏渐变底板：滚动时缩略图会从标题栏下方经过，系统标题同样需要垫一层，
        // 否则深色外观下白字压在浅色缩略图上一样看不清。
        // 注意挂在最外层 VStack 上（和排序按钮同一层），不能进 `ImageGridView`：
        // 标题栏底板应独立于滚动内容，不能跟着每一行重绘。
        .overlay(alignment: .top) {
            TitleScrim()
        }
        .background(UnifiedKeyboardResponder(
            keyboardContext: KeyboardActionService.createBrowserKeyboardContext(
                appState: appState,
                browserWindowState: browserWindowState,
                showDeleteConfirmation: showDeleteConfirmation
            )
        ))
        .onAppear {
            // 如果已经有打开来源，则加载
            if !appState.openURLs.isEmpty {
                viewModel.loadImages(from: appState.openURLs)
            }
        }
        .onChange(of: appState.openURLs) { newURLs in
            // 打开来源发生变化时重新加载
            if !newURLs.isEmpty {
                viewModel.loadImages(from: newURLs)
            }
        }
        // P0-2 修复：通知订阅改用 `.onReceive`，不再用 `onAppear` + `@State cancellables`。
        //
        // 原写法的两个问题：
        //   1. **重复订阅**：`setupNotificationListeners()` 每次 `onAppear` 都新建一个
        //      `sink` 并追加进 `cancellables`。本应用频繁用 `hideAllWindows()`
        //      (`orderOut`) / `makeKeyAndOrderFront` 切换窗口，`onAppear` 可能多次触发，
        //      于是同一条 `.reloadImages` 通知会被处理 N 次，造成重复加载。
        //   2. **永不释放**：负责取消订阅的 `onDisappear` 整块被注释掉，订阅随窗口一直存在。
        //
        // `.onReceive` 的订阅生命周期由 SwiftUI 绑定到视图自身：不会累积，
        // 也不需要手动 `store` / `cancel`，因此从结构上消除了这两个问题。
        .onReceive(NotificationManager.shared.publisher(for: .reloadImages)) { _ in
            viewModel.reloadCurrent()
        }
        // `r` 快捷键：原地刷新当前目录（拾取新增 / 删除的图片）。
        // 走 `refresh()` 而不是 `loadImages()`——前者**不清空列表**，
        // 因此不会闪一帧空态，也不丢当前滚动位置与选中态。
        .onReceive(NotificationManager.shared.publisher(for: .refreshImages)) { _ in
            viewModel.refresh()
        }
    }

    // P0-2 修复：`setupNotificationListeners()` 已删除，
    // `.reloadImages` 的订阅改用体上的 `.onReceive`（见 body），
    // 避免 `onAppear` 每次触发都追加一个永不释放的订阅。

    // 显示删除确认对话框
    private func showDeleteConfirmation(for imageItem: ImageItem) {
        ImageActionService.shared.showDeleteConfirmation(for: imageItem) { confirmed in
            if confirmed {
                self.deleteImageItem(imageItem)
            }
        }
    }

    // 执行删除图片操作
    private func deleteImageItem(_ imageItem: ImageItem) {
        // P0-4：删除了已无意义的 `from: .browser` 参数——原实现里两种视图类型
        // 走的是完全相同的导航逻辑，只有调用方对 nil 的处理不同。
        ImageActionService.shared.deleteImageItemWithNavigation(imageItem) { success, nextImage, error in
            if let error = error {
                print("删除失败: \(error.localizedDescription)")
            }
            // 删除后的导航逻辑已经在 ImageActionService 中处理
        }
    }
}

// MARK: - 提取的视图方法
private extension ImageBrowserView {

    var loadingView: some View {
        ProgressView("加载中...")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func errorView(message: String) -> some View {
        VStack {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundColor(.orange)
            Text(message)
                .multilineTextAlignment(.center)
                .padding()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var emptyView: some View {
        Text("没有找到图片")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var imageGridView: some View {
        ImageGridView(
            appState: appState,
            browserWindowState: browserWindowState
        )
    }
}

// MARK: - ImageGridView 独立组件

/// 列表页的 SwiftUI 容器。真正的滚动、单元格复用、选中和拖拽都交给 AppKit
/// 的 `NSCollectionView`（见 `ImageCollectionViewRepresentable`）。
struct ImageGridView: View {
    @ObservedObject var appState: AppState
    let browserWindowState: BrowserWindowState

    var body: some View {
        ImageCollectionViewRepresentable(
            appState: appState,
            browserWindowState: browserWindowState
        )
        // 原 SwiftUI ScrollView 会把滚动区域延伸到标题栏下方；换成 NSViewRepresentable
        // 后默认只布局在安全区内，会让透明标题栏露出窗口底色并看起来像“不透明”。
        // 只让列表滚动区域忽略顶部安全区，排序按钮与其它控件仍保持在安全区内。
        .ignoresSafeArea(edges: .top)
    }
}

struct ImageBrowserView_Previews: PreviewProvider {
    static var previews: some View {
        ImageBrowserView()
    }
}
