import AppKit
import ApplicationServices
import Foundation

/// QQ音乐 没有脚本接口, 而 macOS 15.4+ 会把第三方发往 MediaRemote 的定向控制命令转交给
/// 系统当前选中的「正在播放」应用(Bilibili / 浏览器 / 其他播放器都可能抢走)。
/// 所以这里通过辅助功能(AX)接口直接按下 QQ音乐 菜单栏「播放控制」里的菜单项,
/// 命令只会落到 QQ音乐 自己身上, 与系统正在播放谁无关。需要用户授予「辅助功能」权限。
enum QQMusicMenuControl {
    enum Item {
        case playPause
        case next
        case previous

        var debugName: String {
            switch self {
            case .playPause: return "playPause"
            case .next: return "next"
            case .previous: return "previous"
            }
        }
    }

    private struct Spec {
        let barTitles: [String]
        let exactTitles: [String]
        let allowFirstItemFallback: Bool
    }

    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// 弹出系统授权提示并把 AlbumSaver 注册进 系统设置 → 隐私与安全性 → 辅助功能 列表。
    /// 必须在主线程调用。
    @discardableResult
    static func requestTrustPrompt() -> Bool {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 在后台队列调用; 成功按下 QQ音乐 对应菜单项返回 true
    static func press(_ item: Item, pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        guard let bar = copyElement(app, kAXMenuBarAttribute) else { return false }
        let barItems = copyChildren(bar)
        let spec = spec(for: item)

        // 1) 优先找标题为「播放控制」的菜单栏项
        for bi in barItems {
            let t = title(of: bi)
            guard !t.isEmpty, spec.barTitles.contains(where: { t == $0 || t.contains($0) }) else { continue }
            if let target = findItem(in: copyChildren(bi), spec: spec, matchedBarItem: true),
               pressElement(target) {
                return true
            }
            // 菜单未展开时个别版本会拒绝直接 Press: 先展开菜单栏项再按
            if AXUIElementPerformAction(bi, kAXPressAction as CFString) == .success {
                Thread.sleep(forTimeInterval: 0.15)
                if let target = findItem(in: copyChildren(bi), spec: spec, matchedBarItem: true),
                   pressElement(target) {
                    return true
                }
            }
        }
        // 2) 菜单栏项标题变了/不是中文时, 退而扫描所有菜单项, 仅按精确标题匹配
        if let target = findItem(in: barItems.flatMap { copyChildren($0) }, spec: spec, matchedBarItem: false) {
            return pressElement(target)
        }
        return false
    }

    private static func spec(for item: Item) -> Spec {
        switch item {
        case .playPause:
            return Spec(barTitles: ["播放控制", "Playback", "Controls"],
                        exactTitles: ["暂停/播放", "播放/暂停", "暂停", "播放", "Play/Pause", "Play", "Pause"],
                        allowFirstItemFallback: true)
        case .next:
            return Spec(barTitles: ["播放控制", "Playback", "Controls"],
                        exactTitles: ["下一首", "下一曲", "Next", "Next Track"],
                        allowFirstItemFallback: false)
        case .previous:
            return Spec(barTitles: ["播放控制", "Playback", "Controls"],
                        exactTitles: ["上一首", "上一曲", "Previous", "Previous Track"],
                        allowFirstItemFallback: false)
        }
    }

    private static func findItem(in menus: [AXUIElement], spec: Spec, matchedBarItem: Bool) -> AXUIElement? {
        let menuItemRole = kAXMenuItemRole as String
        var firstFallback: AXUIElement?
        for menu in menus {
            let items = copyChildren(menu).filter { role(of: $0) == menuItemRole }
            let titled = items.map { ($0, title(of: $0)) }.filter { !$0.1.isEmpty }
            if let hit = titled.first(where: { spec.exactTitles.contains($0.1) }) {
                return hit.0
            }
            if matchedBarItem, spec.allowFirstItemFallback, firstFallback == nil {
                firstFallback = titled.first?.0
            }
        }
        // 只有已确认是「播放控制」菜单时才允许按第一项兜底; 扫描全部菜单时只接受精确标题
        return matchedBarItem ? firstFallback : nil
    }

    private static func pressElement(_ el: AXUIElement) -> Bool {
        AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
    }

    private static func copyAttr(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &value)
        return err == .success ? value : nil
    }

    private static func copyElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        guard let cf = copyAttr(el, attr), CFGetTypeID(cf) == AXUIElementGetTypeID() else { return nil }
        return (cf as! AXUIElement)
    }

    private static func copyChildren(_ el: AXUIElement) -> [AXUIElement] {
        guard let cf = copyAttr(el, kAXChildrenAttribute) else { return [] }
        return (cf as? [AXUIElement]) ?? []
    }

    private static func title(of el: AXUIElement) -> String {
        if let cf = copyAttr(el, kAXTitleAttribute), let s = cf as? String, !s.isEmpty { return s }
        if let cf = copyAttr(el, kAXDescriptionAttribute), let s = cf as? String, !s.isEmpty { return s }
        return ""
    }

    private static func role(of el: AXUIElement) -> String {
        (copyAttr(el, kAXRoleAttribute) as? String) ?? ""
    }
}

/// 没有辅助功能权限、系统媒体控制又被其他应用占用时的说明弹窗
enum QQMusicControlNotice {
    @MainActor
    static func showBlockedAlert() {
        let alert = NSAlert()
        alert.messageText = "要让播放按钮控制 QQ音乐，需要开启「辅助功能」权限"
        alert.informativeText = """
        现在系统媒体控制被其他应用（Bilibili、浏览器或其他播放器）占用，macOS 会把播放/暂停命令转交给它，而不是 QQ音乐。

        QQ音乐 没有提供其他可用的外部控制方式，所以需要在「系统设置 → 隐私与安全性 → 辅助功能」里允许 AlbumSaver。开启后再点一次播放按钮即可（若仍无效，重启一下 AlbumSaver）。
        """
        alert.addButton(withTitle: "去开启")
        alert.addButton(withTitle: "稍后")
        // 全屏播放界面窗口层级比普通弹窗高, 把弹窗抬到它上面, 否则可能被挡住看不见
        alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            _ = QQMusicMenuControl.requestTrustPrompt()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                QQMusicMenuControl.openAccessibilitySettings()
            }
        }
    }
}
