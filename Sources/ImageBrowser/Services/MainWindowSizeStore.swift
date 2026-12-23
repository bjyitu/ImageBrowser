import AppKit

/// 持久化 launch / 列表窗口共用的外框尺寸。
///
/// 两个窗口在显示切换时互相同步边框；这里负责跨进程重启保留最后一次尺寸。
/// 只保存宽高，不保存屏幕位置，避免外接显示器变化后把窗口恢复到不可见区域。
struct MainWindowSizeStore {
    static let shared = MainWindowSizeStore()
    static let minimumSize = NSSize(width: 1200, height: 700)

    private enum Key {
        static let width = "com.imagebrowser.mainWindow.width"
        static let height = "com.imagebrowser.mainWindow.height"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> NSSize? {
        guard defaults.object(forKey: Key.width) != nil,
              defaults.object(forKey: Key.height) != nil else {
            return nil
        }
        let width = defaults.double(forKey: Key.width)
        let height = defaults.double(forKey: Key.height)
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        return NSSize(
            width: max(width, Self.minimumSize.width),
            height: max(height, Self.minimumSize.height)
        )
    }

    func save(_ size: NSSize) {
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return }
        defaults.set(Double(size.width), forKey: Key.width)
        defaults.set(Double(size.height), forKey: Key.height)
    }
}
