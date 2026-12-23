import SwiftUI
import AppKit

class KeyboardActionService {
    static let shared = KeyboardActionService()
    
    private init() {}
    
    // 处理通用的键盘事件
    func handleKeyEvent(
        _ event: NSEvent,
        in context: KeyboardContext,
        isApplicationActive: Bool = NSApplication.shared.isActive
    ) -> Bool {
        guard isApplicationActive else { return false }
        
        switch event.keyCode {
        case 36: // 回车键
            context.onEnter?()
        case 51, 117: // Backspace/Delete键
            context.onDelete?()
        case 42: // 反斜杠键
            context.onBackslash?()
        case 123: // 左箭头键
            context.onLeftArrow?()
        case 124: // 右箭头键
            context.onRightArrow?()
        case 49: // 空格键
            context.onSpace?()
        case 15: // r 键：重新载入当前目录（拾取目录内新增 / 删除的图片）
            context.onRefresh?()
        case 34: // i 键：在终端中查看当前图片的 AI 生成参数
            // 不抢 Cmd/Ctrl/Option 组合键；长按产生的重复事件也不要连续开多个终端窗口。
            guard !event.isARepeat,
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
                return false
            }
            context.onInfo?()
        default:
            return false
        }
        
        return true
    }
}

// MARK: - 键盘上下文工厂方法
extension KeyboardActionService {
    // 为浏览器视图创建键盘上下文
    static func createBrowserKeyboardContext(
        appState: AppState,
        browserWindowState: BrowserWindowState,
        showDeleteConfirmation: @escaping (ImageItem) -> Void
    ) -> KeyboardContext {
        return KeyboardContext(
            onEnter: {
                // 回车键：切换到详情页
                if let selectedID = browserWindowState.selectedImageID,
                   let selectedImage = appState.images.first(where: { $0.id == selectedID }) {
                    NotificationManager.shared.openDetailWindow(with: selectedImage)
                }
            },
            onDelete: {
                // Backspace/Delete键：删除当前图片到回收站
                if let selectedID = browserWindowState.selectedImageID,
                   let selectedImage = appState.images.first(where: { $0.id == selectedID }) {
                    showDeleteConfirmation(selectedImage)
                }
            },
            onBackslash: {
                // 反斜杠键：打开图片所在目录
                if let selectedID = browserWindowState.selectedImageID,
                   let selectedImage = appState.images.first(where: { $0.id == selectedID }) {
                    ImageActionService.shared.openImageDirectory(for: selectedImage)
                }
            },
            onLeftArrow: {
                // 左箭头键：选择上一张图片
                ImageActionService.shared.navigateToPreviousImageInBrowser()
            },
            onRightArrow: {
                // 右箭头键：选择下一张图片
                ImageActionService.shared.navigateToNextImageInBrowser()
            },
            onSpace: nil, // 浏览器视图不处理空格键
            onRefresh: {
                // r 键：重新载入当前目录，拾取新增 / 删除的图片。
                // 走通知而不是直接调用 viewModel，是为了让列表页与详情页共用同一条路径。
                NotificationManager.shared.refreshImages()
            },
            onInfo: {
                // i 键：在终端中查看当前选中图片的 AI 生成参数
                if let selectedID = browserWindowState.selectedImageID,
                   let selectedImage = appState.images.first(where: { $0.id == selectedID }) {
                    PromptTerminalService.shared.openPromptTerminal(for: selectedImage)
                }
            }
        )
    }
    
    // 为详情视图创建键盘上下文
    static func createDetailKeyboardContext(
        switchToBrowserView: @escaping () -> Void,
        deleteCurrentImage: @escaping () -> Void,
        openImageDirectory: @escaping () -> Void,
        showPreviousImage: @escaping () -> Void,
        showNextImage: @escaping () -> Void,
        togglePlayPause: @escaping () -> Void,
        showPrompt: @escaping () -> Void
    ) -> KeyboardContext {
        return KeyboardContext(
            onEnter: { switchToBrowserView() },
            onDelete: { deleteCurrentImage() },
            onBackslash: { openImageDirectory() },
            onLeftArrow: { showPreviousImage() },
            onRightArrow: { showNextImage() },
            onSpace: { togglePlayPause() },
            onRefresh: {
                // r 键：详情页也支持刷新——不关闭详情窗口，后台重新载入当前目录，
                // 标题栏会随装填进度更新（见需求 1）。
                NotificationManager.shared.refreshImages()
            },
            onInfo: { showPrompt() }
        )
    }
}

// 键盘事件上下文
struct KeyboardContext {
    let onEnter: (() -> Void)?
    let onDelete: (() -> Void)?
    let onBackslash: (() -> Void)?
    let onLeftArrow: (() -> Void)?
    let onRightArrow: (() -> Void)?
    let onSpace: (() -> Void)?
    /// `r` 键：重新载入当前目录（拾取新增 / 删除的图片）
    let onRefresh: (() -> Void)?
    /// `i` 键：在终端中查看当前图片的 AI 生成参数
    let onInfo: (() -> Void)?
    
    init(
        onEnter: (() -> Void)? = nil,
        onDelete: (() -> Void)? = nil,
        onBackslash: (() -> Void)? = nil,
        onLeftArrow: (() -> Void)? = nil,
        onRightArrow: (() -> Void)? = nil,
        onSpace: (() -> Void)? = nil,
        onRefresh: (() -> Void)? = nil,
        onInfo: (() -> Void)? = nil
    ) {
        self.onEnter = onEnter
        self.onDelete = onDelete
        self.onBackslash = onBackslash
        self.onLeftArrow = onLeftArrow
        self.onRightArrow = onRightArrow
        self.onSpace = onSpace
        self.onRefresh = onRefresh
        self.onInfo = onInfo
    }
}

// 统一的键盘响应视图
struct UnifiedKeyboardResponder: NSViewRepresentable {
    let keyboardContext: KeyboardContext
    
    func makeNSView(context: Context) -> NSView {
        let view = UnifiedKeyboardView()
        view.setupContext(keyboardContext)
        
        // 使视图成为第一响应者
        DispatchQueue.main.async { [weak view] in
            guard let view, let window = view.window,
                  window.firstResponder !== view else { return }
            window.makeFirstResponder(view)
        }
        
        return view
    }
    
    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? UnifiedKeyboardView)?.setupContext(keyboardContext)
    }
}

// 统一的键盘视图类
class UnifiedKeyboardView: NSView {
    private var keyboardContext: KeyboardContext?
    private var keyMonitor: Any?
    
    deinit {
        removeKeyMonitor()
    }
    
    /// 窗口内是否存在本地键盘监听，供回归测试检查生命周期。
    var hasKeyMonitor: Bool {
        keyMonitor != nil
    }
    
    override var acceptsFirstResponder: Bool {
        return true
    }
    
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removeKeyMonitor()
        } else {
            installKeyMonitor()
        }
    }
    
    func setupContext(_ context: KeyboardContext) {
        self.keyboardContext = context
    }
    
    override func keyDown(with event: NSEvent) {
        if !handleKeyDown(event) {
            super.keyDown(with: event)
        }
    }
    
    @discardableResult
    func handleKeyDown(
        _ event: NSEvent,
        isApplicationActive: Bool = NSApplication.shared.isActive
    ) -> Bool {
        guard let keyboardContext else { return false }
        return KeyboardActionService.shared.handleKeyEvent(
            event,
            in: keyboardContext,
            isApplicationActive: isApplicationActive
        )
    }
    
    /// NSCollectionView 成为第一响应者后会吞掉删除、r、\、i 等按键。
    /// 这里在事件进入响应者链之前，按“仅当前 key window”转发给本视图的键盘上下文；
    /// 左右键也统一由 KeyboardActionService 处理，避免和 NSCollectionView 自带的方向键导航重复执行。
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window,
                  window.isKeyWindow, event.window === window else {
                return event
            }
            // 保留未来在窗口内编辑文本时的正常输入，不让快捷键抢走文本控件的事件。
            if window.firstResponder is NSTextView {
                return event
            }
            return self.handleKeyDown(event) ? nil : event
        }
    }
    
    private func removeKeyMonitor() {
        guard let keyMonitor else { return }
        NSEvent.removeMonitor(keyMonitor)
        self.keyMonitor = nil
    }
}
