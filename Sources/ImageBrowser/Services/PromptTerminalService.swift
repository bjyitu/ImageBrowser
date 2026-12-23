import AppKit

/// 按 `i` 查看当前图片的 AI 生成参数。
///
/// 实现方式：在临时目录生成一个 `.command` 脚本，再交给系统用 Terminal 打开。
/// 这样不需要 AppleScript 的「自动化」权限，也不必把路径拼进 AppleScript 字符串。
/// 脚本执行完会 `exec -l` 一个交互式登录 shell，复用同一个 Terminal 窗口继续输入命令；
/// 不再停在 `read` 等待回车，也不会留下无法继续操作的 `[Process completed]` 窗口。
/// 使用 `-l` 是为了让 Terminal 仍把它当作登录 shell，避免关闭时把它当成额外进程而弹出终止确认。
final class PromptTerminalService {
    static let shared = PromptTerminalService()

    private init() {}

    // 与用户手工执行的命令保持一致。
    private let venvActivatePath = "/Volumes/Library/code/SI/venv/bin/activate"
    private let pinfoPath = "/Volumes/Library/code/SI/older/pinfo.py"
    private let scriptDirectoryName = "ImageBrowserPromptScripts"

    /// 为给定图片生成 `.command` 脚本并在 Terminal 中执行。
    func openPromptTerminal(for image: ImageItem) {
        let fileManager = FileManager.default

        guard fileManager.fileExists(atPath: pinfoPath) else {
            showError("找不到 pinfo.py", detail: pinfoPath)
            return
        }
        guard fileManager.fileExists(atPath: venvActivatePath) else {
            showError("找不到 Python 虚拟环境", detail: venvActivatePath)
            return
        }

        do {
            let scriptURL = try makeScript(imagePath: image.url.path)
            try openInTerminal(scriptURL)
        } catch {
            showError("无法在终端中查看 Prompt", detail: error.localizedDescription)
        }
    }

    // MARK: - 生成脚本

    /// 生成 `.command` 脚本。
    ///
    /// - Parameters:
    ///   - venvActivatePath / pinfoPath: 生产调用传 nil，使用固定路径；
    ///     单元测试可注入临时假脚本，验证同一套生成模板能回到交互式 shell。
    func makeScript(
        imagePath: String,
        venvActivatePath: String? = nil,
        pinfoPath: String? = nil
    ) throws -> URL {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent(scriptDirectoryName, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanOldScripts(in: directory)

        let activatePath = venvActivatePath ?? self.venvActivatePath
        let promptPath = pinfoPath ?? self.pinfoPath
        let scriptURL = directory.appendingPathComponent("IBPrompt-\(UUID().uuidString).command")
        let script = """
        #!/bin/zsh
        # 由 ImageBrowser 生成：按 i 查看当前图片的 AI 生成参数。
        source \(shellQuoted(activatePath))
        python \(shellQuoted(promptPath)) \(shellQuoted(imagePath))
        exit_code=$?
        echo
        if [ "$exit_code" -ne 0 ]; then
          echo "pinfo.py 退出码：$exit_code"
        fi
        echo "—— 查看完毕，已回到可输入命令的终端 ——"
        exec -l "${SHELL:-/bin/zsh}" -i
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        return scriptURL
    }

    /// zsh 单引号字符串：除单引号本身外不做任何展开；单引号用 `'\''` 转义。
    private func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 只清理一天前的旧脚本，避免影响刚生成、Terminal 可能还没读完的文件。
    private func cleanOldScripts(in directory: URL) {
        let fileManager = FileManager.default
        guard let items = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        for item in items {
            guard let values = try? item.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = values.contentModificationDate,
                  modified < cutoff else { continue }
            try? fileManager.removeItem(at: item)
        }
    }

    // MARK: - 打开 Terminal

    private func openInTerminal(_ scriptURL: URL) throws {
        guard let terminalURL = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: "com.apple.Terminal"
        ) else {
            throw NSError(
                domain: "PromptTerminalService",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "找不到系统 Terminal 应用"]
            )
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(
            [scriptURL],
            withApplicationAt: terminalURL,
            configuration: configuration
        ) { [weak self] _, error in
            guard let error = error else { return }
            DispatchQueue.main.async {
                self?.showError("无法打开终端", detail: error.localizedDescription)
            }
        }
    }

    private func showError(_ message: String, detail: String) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = message
            alert.informativeText = detail
            alert.alertStyle = .warning
            alert.addButton(withTitle: "好")
            alert.runModal()
        }
    }
}
