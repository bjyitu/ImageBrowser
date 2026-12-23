import SwiftUI
import Combine
import UniformTypeIdentifiers
import AppKit

@main
@available(macOS 12.0, *)
struct ImageBrowserApp: App {
    
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    init() {
        // 设置应用激活策略为常规应用，使其在 Dock 中显示并能够正常显示窗口
        print("Initializing ImageBrowserApp")
        NSApplication.shared.setActivationPolicy(.regular)
    }
    
    var body: some Scene {
        // 启动窗口
        // P0-2 修复：原先在 `LaunchView` 上挂了 `.onAppear { onAppear() }` 来注册 6 个
        // 全局通知订阅。该回调每次触发都会**追加**一批新订阅且永不释放，
        // 而 `LaunchView` 所在的启动窗口会被 `hideAllWindows()` 反复 `orderOut`，
        // 回调可能多次触发，导致同一条通知被重复处理。
        // 应用级订阅已移入 `AppDelegate.applicationDidFinishLaunching`（整生命周期只注册一次）。
        WindowGroup {
            LaunchView()
        }
        .windowStyle(.hiddenTitleBar)
        // 防止文件打开时创建新窗口
        .handlesExternalEvents(matching: [])
        .commands {
            // 移除新建窗口命令，因为我们有自己的窗口管理
            CommandGroup(replacing: .newItem) { }
            
            // 添加自定义文件菜单
            CommandGroup(after: .newItem) {
                Button("打开...") {
                    // 调用打开对话框
                    appDelegate.openImageFolder()
                }
                .keyboardShortcut("o", modifiers: .command)
            }
        }
    }
}

// AppDelegate 用于处理 macOS 12 的窗口管理
class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var browserWindow: NSWindow?
    var detailWindow: NSWindow?
    
    /// P0-2 修复：应用级通知订阅的持有者。
    /// 由 `AppDelegate`（生命周期等同于整个进程）持有，而不再放在 `App`/`View` 的
    /// `@State` 里——后者会在每次 `onAppear` 时被追加新订阅且无法回收。
    private var cancellables = Set<AnyCancellable>()
    
    /// 注册应用级通知订阅。
    ///
    /// **P0-2 修复**：本方法只在 `applicationDidFinishLaunching` 中调用一次，
    /// 从结构上保证「整个应用生命周期内恰好订阅一次」。
    ///
    /// 原实现把这些订阅放在 `ImageBrowserApp.onAppear()` 里，由 `LaunchView`
    /// 的 `.onAppear` 驱动；而启动窗口会被 `hideAllWindows()` 反复 `orderOut`、
    /// 再由 `openLaunchWindow()` 重新前置，`.onAppear` 可能多次触发，
    /// 于是每次触发都会多出一批订阅——同一条通知会被处理多次。
    private func setupNotificationSubscriptions() {
        let manager = NotificationManager.shared
        
        // 监听打开文件夹选择对话框的通知
        manager.publisher(for: .openImageFolder)
            .sink { [weak self] _ in
                self?.openImageFolder()
            }
            .store(in: &cancellables)
        
        // 监听打开列表窗口的通知
        manager.publisher(for: .openBrowserWindow)
            .sink { [weak self] notification in
                // 默认情况下需要重新加载图片，除非明确指定不需要
                let shouldReloadImages = (notification.userInfo?["shouldReloadImages"] as? Bool) ?? true
                self?.openBrowserWindow(shouldReloadImages: shouldReloadImages)
            }
            .store(in: &cancellables)
        
        // 监听打开详情窗口的通知
        manager.publisher(for: .openDetailWindow)
            .sink { [weak self] notification in
                if let userInfo = notification.userInfo,
                   let imageItem = userInfo["imageItem"] as? ImageItem {
                    print("Opening detail window for image: \(imageItem.name)")
                    // 打开详情窗口
                    self?.openDetailWindow(with: imageItem)
                } else {
                    print("Failed to extract imageItem from notification")
                }
            }
            .store(in: &cancellables)
        
        // 监听直接打开图片文件的通知
        manager.publisher(for: .openImageFile)
            .sink { [weak self] notification in
                if let userInfo = notification.userInfo,
                   let fileURL = userInfo["fileURL"] as? URL {
                    self?.openImageFile(fileURL)
                } else {
                    print("Failed to extract fileURL from notification")
                }
            }
            .store(in: &cancellables)
        
        // 监听显示启动窗口的通知
        manager.publisher(for: .showLaunchWindow)
            .sink { [weak self] _ in
                print("Opening launch window")
                self?.openLaunchWindow()
            }
            .store(in: &cancellables)
        
        // **P1-14 修复**：列表窗口标题改为直接订阅 `AppState.images`，单一数据源。
        //
        // 原来由三条通道驱动同一个 `updateBrowserWindowTitle()`：
        //   1. `ImageBrowserView.onChange(of: appState.images)` 发 `.updateBrowserWindowTitle` 通知
        //   2. `ImageActionService` 在删除导航后发同一通知
        //   3. `openBrowserWindow` 里直接调用
        // 其中 1 与 2 会在"删除图片"时重复触发（删除本身就会改变 images）。
        //
        // 现在只要 `images` 发生变化就会自动刷新标题，无论变化来自哪里、视图是否可见。
        // 由于 P0-1 已保证 `images` 的所有写入都发生在主线程，这里的订阅也在主线程回调。
        //
        // 第 1 步优化：标题现在还会显示"（已载入 N）"，因此除了 `images` 之外，
        // 还要一并订阅 `isBatchFilling` / `loadTotalCount`——否则"装填结束"这一刻
        // 不伴随 `images` 变化，标题上的"（已载入 N）"会一直留着不消失。
        Publishers.CombineLatest3(
            AppState.shared.$images,
            AppState.shared.$isBatchFilling,
            AppState.shared.$loadTotalCount
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _, _, _ in
            self?.applyBrowserWindowTitle()
        }
        .store(in: &cancellables)
    }
    
    func applicationWillFinishLaunching(_ notification: Notification) {
        // 注册Apple事件处理器（用于"Open With"功能）
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleAppleEvent(_:with:)),
            forEventClass: kCoreEventClass,
            andEventID: kAEOpenDocuments
        )
    }
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        // 应用启动完成后的初始化工作
        print("Application did finish launching")  
        
        // P0-2 修复：应用级通知订阅在这里注册，整生命周期恰好一次。
        // 必须放在下方那些 `return`（Apple Event / 命令行参数提前打开文件）**之前**，
        // 否则带文件参数启动时这些订阅根本不会被注册，后续通知全部失效。
        setupNotificationSubscriptions()

        // launch 与列表窗口共享尺寸；任何一边调整大小都持久化，供下次启动恢复。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(mainWindowDidResize(_:)),
            name: NSWindow.didResizeNotification,
            object: nil
        )
        
        // 添加本地滚轮事件监听（针对应用内窗口）
        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            // 只在详情窗口显示时处理滚轮事件
            if let detailWindow = self.detailWindow, detailWindow.isVisible {
                // 转发滚轮事件到通知中心
                NotificationManager.shared.post(name: .scrollWheel, object: event)
            }
            return event
        }
        
        // 检查是否有启动时传递的文件URL（适用于Open With机制）
        if let url = NSAppleEventManager.shared().currentAppleEvent?.paramDescriptor(forKeyword: keyDirectObject)?.stringValue {
            let fileURL = URL(fileURLWithPath: url)
            if ImageLoaderService.shared.isImageFile(fileURL) {
                openImageFile(fileURL)
                return
            }
        }
        
        // 检查命令行参数（适用于直接执行可执行文件的情况）
        let arguments = CommandLine.arguments
        // print("Command line arguments: \(arguments)")
        
        if arguments.count > 1 {
            for i in 1..<arguments.count {
                let arg = arguments[i]
                let fileURL = URL(fileURLWithPath: arg)
                
                if ImageLoaderService.shared.isImageFile(fileURL) {
                    openImageFile(fileURL)
                    return
                }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
            // 检查是否有窗口已经显示
            let visibleWindows = NSApplication.shared.windows.filter { $0.isVisible }
            if visibleWindows.isEmpty {
                self.openLaunchWindow()
            } else {
                self.restoreLaunchWindowSizeIfNeeded()
                print("Windows already visible, skipping launch window")
            }
        }
    }
    
    // 处理从Finder或其他应用打开图片文件
    func application(_ application: NSApplication, open urls: [URL]) {
        print("=== Application open called ===")
        print("Files: \(urls.map { $0.path })")
        // 确保应用成为前台应用
        NSApp.activate(ignoringOtherApps: true)
        // 延迟处理，确保应用已经完全启动
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
            self.handleFileOpen(urls)
        }
    }
    
    // 统一的文件打开处理方法
    //
    // Finder 多选“打开方式”、`application(_:open:)`、Apple Event 最终都汇到这里。
    // 与面板/拖拽保持同一套分派：单张图片走“扫父目录 + 定位”，其余走字面量集合。
    private func handleFileOpen(_ urls: [URL]) {
        openSelection(urls)
    }
    
    // 处理单个文件打开（兼容旧API）
    func application(_ application: NSApplication, openFile filename: String) -> Bool {
        // 直接调用主方法处理，避免重复逻辑
        let url = URL(fileURLWithPath: filename)
        self.application(application, open: [url])
        return true
    }
    
    // 处理Apple事件（用于"Open With"功能）
    @objc func handleAppleEvent(_ event: NSAppleEventDescriptor, with replyEvent: NSAppleEventDescriptor) {
        if event.eventClass == kCoreEventClass && event.eventID == kAEOpenDocuments {
            // 获取文件列表
            if let files = event.paramDescriptor(forKeyword: keyDirectObject) {
                if files.descriptorType == typeAEList {
                    // 多选：收齐后走与 application(_:open:) 相同的分派
                    var urls: [URL] = []
                    for i in 1...files.numberOfItems {
                        if let filePath = files.atIndex(i)?.stringValue {
                            urls.append(URL(fileURLWithPath: filePath))
                        }
                    }
                    openSelection(urls)
                } else if let filePath = files.stringValue {
                    // 处理单个文件/目录
                    openSelection([URL(fileURLWithPath: filePath)])
                }
            }
        }
    }
    
    func openBrowserWindow(shouldReloadImages: Bool = true) {
        print("Opening browser window using AppKit, shouldReloadImages: \(shouldReloadImages)")
        
        // 只有 launch 窗口可见时，才把它的当前尺寸带给列表窗口。
        // 从列表页自己重新打开其它目录时，不应被隐藏的 launch 窗口旧尺寸覆盖。
        let visibleLaunchFrame = launchWindow?.isVisible == true ? launchWindow?.frame : nil

        // 隐藏其他窗口
        hideAllWindows()
        
        if browserWindow == nil {
            let contentView = ImageBrowserView()
            let hostingController = NSHostingController(rootView: contentView)
            
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            //全透明
            window.titlebarAppearsTransparent = true
            //毛玻璃
            // window.titlebarAppearsTransparent = false
            // window.titleVisibility = .visible
            // window.backgroundColor = NSColor.windowBackgroundColor
            //隐藏标题栏
            // window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.contentViewController = hostingController
            if let visibleLaunchFrame {
                window.setFrame(visibleLaunchFrame, display: false)
            } else {
                if let savedSize = MainWindowSizeStore.shared.load() {
                    var frame = window.frame
                    frame.size = savedSize
                    window.setFrame(frame, display: false)
                }
                window.center()
            }
            window.makeKeyAndOrderFront(nil)
            
            // 设置窗口代理以监听关闭事件
            window.delegate = self
            
            browserWindow = window
            
            // 初始更新窗口标题
            updateBrowserWindowTitle()
        } else {
            if let visibleLaunchFrame {
                browserWindow?.setFrame(visibleLaunchFrame, display: false)
            }
            browserWindow?.makeKeyAndOrderFront(nil)
            // 更新窗口标题
            updateBrowserWindowTitle()
            
            // 只有在需要重新加载图片时才发送通知
            if shouldReloadImages, !AppState.shared.openURLs.isEmpty {
                // 由 ImageBrowserView 重新加载当前这一组来源
                NotificationManager.shared.post(name: .reloadImages)
            }
        }
    }
    
    func updateBrowserWindowTitle() {
        applyBrowserWindowTitle()
    }
    
    /// 按图片数量设置列表窗口标题。
    ///
    /// P1-14 修复：抽出为独立方法，供两处复用——
    /// 建窗时的首次设置，以及订阅 `AppState.shared.$images` 后的自动刷新。
    ///
    /// 第 1 步优化：分批装填期间显示为 `共 总量 张图片（已载入 N）`，
    /// 装填结束后自动退回 `共 总量 张图片`。口径由 `AppState` 统一提供
    ///（`displayTotalCount` / `loadingCountSuffix`），保证与详情页标题一致。
    private func applyBrowserWindowTitle() {
        guard let window = browserWindow else { return }
        let appState = AppState.shared
        guard !appState.images.isEmpty else {
            window.title = "图片浏览器"
            return
        }
        window.title = "共 \(appState.displayTotalCount) 张图片\(appState.loadingCountSuffix)"
    }
    
    /// 按图片尺寸为详情窗口定尺寸并居中。
    ///
    /// **P1-6 回归修复**：详情窗口从"每次新建"改为"复用单例"之后，
    /// `window.contentViewController = ...` 会让 AppKit 按新内容的最小 fitting size
    /// 收缩窗口；而这会儿图片还没解码完（P0-3 之后解码已异步化），视图处于
    /// "加载中"占位态（`frame(minWidth: 50, minHeight: 50)`），于是窗口被缩到极小。
    /// 原实现每次都新建窗口并 `center()`，恰好掩盖了这个问题。
    ///
    /// 现在由窗口的持有者（AppDelegate）在打开时按 `ImageItem.size` 直接定尺寸，
    /// 不再依赖视图 onAppear 里那套"首次定位"启发式。
    private func sizeDetailWindow(_ window: NSWindow, for imageItem: ImageItem, screenFrame: CGRect) {
        let size = ImageDetailViewModel.windowSize(
            forImageSize: imageItem.size,
            screenVisibleFrame: screenFrame
        )
        let origin = CGPoint(
            x: screenFrame.origin.x + (screenFrame.width - size.width) / 2,
            y: screenFrame.origin.y + (screenFrame.height - size.height) / 2
        )
        window.setFrame(NSRect(origin: origin, size: size), display: true)
    }
    
    func openDetailWindow(with imageItem: ImageItem) {
        // P1-6 回归修复：必须在 hideAllWindows() **之前**取屏幕。
        // 隐藏全部窗口后就没有 key window 了，`NSScreen.main` 会退回"带菜单栏的主屏"，
        // 多显示器下会把详情窗口摆到错误的屏幕上。
        let screenFrame = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1024, height: 768)
        
        // 隐藏其他窗口
        hideAllWindows()
        
        // 每次都构造新的内容视图；窗口实例本身复用（理由见下）
        let contentView = ImageDetailView(imageItem: imageItem)
        let hostingController = NSHostingController(rootView: contentView)
        
        // **P1-6 回归修复**：禁止 NSHostingController 反向决定窗口尺寸。
        // 详情窗口复用后，替换 contentViewController 会触发 AppKit 按新内容的最小
        // fitting size 收缩窗口（此时视图还在"加载中"占位态），表现为"窗口非常小"。
        // 窗口尺寸改由下面显式设置，因此这里也不需要它自动撑开。
        if #available(macOS 13.0, *) {
            hostingController.sizingOptions = []
        }
        
        // **P1-6 修复：复用同一个详情窗口，不再每次 NSWindow(...) 新建。**
        //
        // 原实现每次打开都新建窗口并覆盖 detailWindow，旧窗口既不 close() 也不置 nil。
        // 实测（AppKit 真实运行）：被 orderOut 的窗口仍被 AppKit 强引用持有，
        // 且一直留在 NSApp.windows 中——丢掉全部强引用后 weak 引用依然存活。
        //
        // 而本应用的详情页退出路径恰好是"隐藏"而非"关闭"：
        // 双击 / 回车 → switchToBrowserView() → orderOut(nil)。
        // 因此窗口累积不是异常路径，而是设计的必然结果。
        //
        // 连带的代价比"多几个 NSWindow"更重：
        //   窗口 → NSHostingController<ImageDetailView> → @StateObject ImageDetailViewModel
        //   → 其私有的 NSCache（上限 20 张 / 2000MB）
        // 每 abandon 一个详情窗口就可能连带留下最多 20 张全尺寸解码图。
        //
        // 复用窗口的同时替换 contentViewController：旧的 NSHostingController 会被释放，
        // 它持有的 ViewModel 与图片缓存随之释放，不再累积。
        if let window = detailWindow {
            window.contentViewController = hostingController
            window.title = "\(imageItem.name)"
            
            // 先同步定好尺寸再显示：避免先闪出一个被内容收缩的小窗口
            sizeDetailWindow(window, for: imageItem, screenFrame: screenFrame)
            window.makeKeyAndOrderFront(nil)
            
            // 再于下一轮 runloop 重新应用一次尺寸：
            // 内容替换触发的自动布局可能在本轮之后再次改动窗口尺寸，
            // 这里确保最终尺寸仍然是按图片算出来的那个。
            DispatchQueue.main.async {
                window.makeKeyAndOrderFront(nil)
                self.sizeDetailWindow(window, for: imageItem, screenFrame: screenFrame)
            }
            return
        }
        
        // 首次打开：创建窗口，并配置只需做一次的外观属性
        //
        // 用 `DetailWindow` 而不是 `NSWindow`：详情窗口是 `.fullSizeContentView`，
        // SwiftUI 内容铺满整窗，挂在根视图上的双击手势会把标题栏（尤其标题文字）
        // 也算进"双击返回列表"，导致窗口失焦时点一下标题文字就退回列表。
        // 现在双击判定下沉到窗口层并排除标题栏，详见 `DetailWindow.swift`。
        let window = DetailWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1024, height: 600),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        
        // 内容区真实双击 → 通知当前详情页返回列表（标题栏双击已被窗口过滤）。
        window.onContentDoubleClick = {
            NotificationManager.shared.detailWindowContentDoubleClick()
        }
        
        window.title = "\(imageItem.name)"
        window.titlebarAppearsTransparent = true
        // 设置标题栏背景色为透明
        window.titlebarSeparatorStyle = .none
        window.contentViewController = hostingController
        
        // P1-6 回归修复：原来这里是 window.center()（固定 1024×600）。
        // 改为直接按图片尺寸定尺寸并居中，与复用路径保持一致。
        sizeDetailWindow(window, for: imageItem, screenFrame: screenFrame)
        
        // 设置窗口层级，确保显示在其他窗口前面
        // window.level = .floating
        
        window.makeKeyAndOrderFront(nil)
        
        // 确保窗口成为键窗口，这对于回车键触发的窗口特别重要
        DispatchQueue.main.async {
            window.makeKeyAndOrderFront(nil)
            self.sizeDetailWindow(window, for: imageItem, screenFrame: screenFrame)
        }
        
        // 启用窗口背景拖拽功能
        window.isMovableByWindowBackground = true
        
        detailWindow = window
    }
    
    func openLaunchWindow() {
        // 先记录列表窗口的边框，再隐藏所有窗口；回到 launch 时复用同一外框尺寸。
        let browserFrame = browserWindow?.frame
        
        // 隐藏其他窗口
        hideAllWindows()
        
        // 如果已经有启动窗口，则显示它
        if let launchWindow {
            if let browserFrame {
                launchWindow.setFrame(browserFrame, display: true)
            } else {
                restoreLaunchWindowSizeIfNeeded()
            }
            launchWindow.makeKeyAndOrderFront(nil)
        }
    }

    @objc func mainWindowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        guard window === browserWindow || window === launchWindow else { return }
        MainWindowSizeStore.shared.save(window.frame.size)
    }

    /// 冷启动时把上次最后调整的窗口尺寸恢复到 SwiftUI 创建的 launch 窗口。
    /// 只在列表窗口尚未创建时使用，避免覆盖从列表切回 launch 的当前尺寸。
    private func restoreLaunchWindowSizeIfNeeded() {
        guard browserWindow == nil,
              let launchWindow,
              let savedSize = MainWindowSizeStore.shared.load() else { return }
        var frame = launchWindow.frame
        frame.size = savedSize
        guard frame != launchWindow.frame else { return }
        launchWindow.setFrame(frame, display: true)
    }

    /// SwiftUI `WindowGroup` 创建的 launch 窗口（AppDelegate 不持有它的所有权）。
    private var launchWindow: NSWindow? {
        NSApplication.shared.windows.first {
            $0.contentViewController is NSHostingController<LaunchView>
        }
    }
    
    private func hideAllWindows() {
        for window in NSApplication.shared.windows {
            window.orderOut(nil)
        }
    }
    
    // MARK: - 直接打开图片文件功能
    
    func openImageFile(_ fileURL: URL) {
        // 检查是否为图片文件
        guard ImageLoaderService.shared.isImageFile(fileURL) else {
            return
        }
        
        // 获取文件所在目录
        let folderURL = fileURL.deletingLastPathComponent()
        
        // P1-9 修复：目录扫描移出主线程。
        //
        // 原实现在这里**同步**调用 `loadImagesFromFolder`——它会递归枚举整个目录、
        // 并发读完全部文件头（`group.wait()` 阻塞至最后一个完成）才返回。
        // 20000 张的目录实测约 0.42 s（热缓存），期间主线程完全无法处理事件，
        // 而且还没到 `openDetailWindow`，所以用户连窗口都看不到。
        //
        // 现在改为后台加载，完成后回主线程定位目标图片并打开详情窗口。
        // 注意：仍然要在列表里取那个"正牌" ImageItem 才能开详情页——
        // 详情页的上一张/下一张导航与 "i/n" 标题都依赖它在 AppState.images 中的
        // 位置，因此不能自己临时 new 一个（那会因 UUID 不同而定位失败）。
        loadImagesInBackground(folderURL) { [weak self] imageItems in
            guard let self = self else { return }
            
            // 从已加载的图片列表中找到对应的图片项（使用URL路径比较）
            guard let imageItem = imageItems.first(where: { $0.url.path == fileURL.path }) else {
                print("Error: Could not find image in loaded list: \(fileURL.path)")
                return
            }
            
            // 同步设置列表页的选中状态
            AppState.shared.browserWindowState.select(imageItem)
            
            // 隐藏其他窗口并打开详情窗口
            self.hideAllWindows()
            self.openDetailWindow(with: imageItem)
            
            // 确保应用成为前台应用
            NSApp.activate(ignoringOtherApps: true)
        }
    }
    
    /// P1-9 修复：把目录扫描从主线程移到后台队列，完成后回主线程写入 `AppState`。
    ///
    /// - Parameter completion: 在主线程回调，参数为本次加载出的图片列表。
    private func loadImagesInBackground(_ folderURL: URL, completion: @escaping ([ImageItem]) -> Void) {
        // P0-1 线程契约：可复用的旧 ImageItem 快照必须在主线程取好再带进后台。
        let reusableItems = AppState.shared.openURLs == [folderURL] ? AppState.shared.images : []
        // 1010需求：排序方式同样在主线程读取后带进后台
        let sortType = AppState.shared.sortType
        
        Task.detached(priority: .userInitiated) {
            // 走与多选相同的入口：单目录也会带上虚拟根前缀，后续 ViewModel
            // 复用这些 item 时前缀一致，不会出现“重载后详情页找不到当前图片”。
            let imageItems = ImageLoaderService.shared.loadImages(
                from: [folderURL],
                shouldReuseItems: true,
                sortType: sortType,
                reusableItems: reusableItems
            )

            // Finder 单图打开不经过 ImageBrowserViewModel 的分批入口，而会把
            // 完整列表直接写入 AppState 并立刻打开详情。这里必须先补齐像素尺寸：
            // 详情窗口按 imageItem.size 定尺寸，列表布局也不能拿到 1×1 占位值。
            // 这保留原有“整目录加载完再开详情”的语义；普通目录浏览走分批路径。
            let missing = imageItems.indices.filter { !imageItems[$0].isPixelSizeLoaded }
            let sizes = await ImageDimensionsLoader.loadSizes(
                for: missing.map { imageItems[$0].url },
                maxConcurrent: 8
            )

            await MainActor.run {
                for (offset, itemIndex) in missing.enumerated() {
                    if let size = sizes[offset] {
                        imageItems[itemIndex].setPixelSize(size)
                    }
                }
                // P0-1 修复：统一走 AppState 的主线程写入接口，不再直接赋值 images。
                AppState.shared.setImages(imageItems)
                AppState.shared.openURLs = [folderURL]
                completion(imageItems)
            }
        }
    }
    
    // MARK: - NSWindowDelegate
    
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        print("Window close requested: \(sender.title)")
        
        // 检查关闭的是否是浏览器窗口
        if sender == browserWindow {
            // 检查是否有其他可见窗口
            let visibleWindows = NSApplication.shared.windows.filter { $0.isVisible }
            // 如果没有其他可见窗口，退出应用
            if visibleWindows.count <= 1 { // 只包含当前即将关闭的窗口
                NSApplication.shared.terminate(nil)
                return false // 阻止默认关闭行为，因为我们已经处理了退出
            }
        }
        // 默认允许关闭
        return true
    }
    
    // MARK: - 文件菜单功能
    
    func openImageFolder() {
        // 创建文件选择面板，允许选择文件夹和图片文件（支持多选）
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.canCreateDirectories = false
        panel.title = "选择图片文件夹或图片文件（可多选）"
        panel.prompt = "选择"
        
        // 设置允许的文件类型
        panel.allowedContentTypes = [
            UTType.jpeg,
            UTType.png,
            UTType.gif,
            UTType.bmp,
            UTType.tiff,
            UTType.webP
        ]
        
        // 显示面板并处理结果
        if panel.runModal() == .OK {
            openSelection(panel.urls)
        }
    }
    
    /// 统一处理一次“打开选择”：
    ///
    /// - 过滤后只剩 1 张图片 → 走旧语义：扫它所在目录、定位到它、开详情；
    /// - 其余（单/多目录、多图片、混合）→ 字面量集合：目录递归、文件只取自身。
    ///
    /// 这是面板、拖拽、Finder 打开三条入口共用的分派点。
    func openSelection(_ urls: [URL]) {
        let picked = urls.filter { url in
            ImageLoaderService.shared.isImageFile(url) || ImageLoaderService.shared.isDirectory(url)
        }
        guard !picked.isEmpty else { return }
        
        if picked.count == 1, ImageLoaderService.shared.isImageFile(picked[0]) {
            NotificationManager.shared.openImageFile(picked[0])
            return
        }
        
        // 集合没变时 `onChange` 不会触发，需要显式 reload；变了则交给 `onChange` 单通道加载。
        let selectionChanged = Set(AppState.shared.openURLs) != Set(picked)
        AppState.shared.openURLs = picked
        NotificationManager.shared.openBrowserWindow(shouldReloadImages: !selectionChanged)
    }
}
