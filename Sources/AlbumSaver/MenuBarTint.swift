import SwiftUI
import AppKit

/// 菜单栏背景由系统用桌面壁纸绘制。这里把系统壁纸换成与当前画面同色的渐变图, 菜单栏就会跟着变色。
/// 原壁纸地址保存在 UserDefaults, 关闭或退出时还原(崩溃后下次启动也会还原)。
@MainActor
final class MenuBarTint {
    private let key = "originalWallpapers"
    private let dir = Dirs.make(.cachesDirectory, "menubar")
    private var counter = 0
    private(set) var active = false

    private func screenId(_ s: NSScreen) -> String { s.localizedName }

    // 整份系统壁纸配置的备份(任何类型的壁纸都能原样还原)
    private let indexURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
    private let backupURL = Dirs.make(.applicationSupportDirectory, "wallpaper-backup").appendingPathComponent("Index.plist")

    /// 解析 Index.plist: 当前桌面是否正在使用我们生成的渐变图(只看当前选中的壁纸, 不看文件里的残留字符串)
    func currentIsTinted() -> Bool {
        guard let data = try? Data(contentsOf: indexURL),
              let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let displays = d["Displays"] as? [String: Any] else { return false }
        for (_, v) in displays {
            guard let disp = v as? [String: Any], let desk = disp["Desktop"] as? [String: Any],
                  let content = desk["Content"] as? [String: Any], let choices = content["Choices"] as? [[String: Any]] else { continue }
            for c in choices {
                for f in (c["Files"] as? [[String: Any]]) ?? [] {
                    if let r = f["relative"] as? String, r.contains("AlbumSaver/menubar") { return true }
                }
            }
        }
        return false
    }

    /// 当前壁纸不是我们换上的时, 才备份(这样用户重新选了壁纸也会被记录)
    private func backupIndexIfNeeded() {
        guard !currentIsTinted(), let data = try? Data(contentsOf: indexURL) else { return }
        do { try data.write(to: backupURL); NSLog("AS tint backed up Index.plist (\(data.count) bytes)") }
        catch { NSLog("AS tint backup error: \(error)") }
    }

    private func restoreIndexFromBackup() -> Bool {
        guard let data = try? Data(contentsOf: backupURL) else { return false }
        do { try data.write(to: indexURL) } catch { NSLog("AS tint index restore error: \(error)"); return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        p.arguments = ["WallpaperAgent"]
        try? p.run(); p.waitUntilExit()
        NSLog("AS tint restored Index.plist from backup, WallpaperAgent restarted")
        return true
    }

    var needsRestore: Bool { active || currentIsTinted() }
    /// 菜单栏颜色由 Dock 进程缓存, 换壁纸后不会自己刷新, 需要让 Dock 重载(窗口已盖住桌面, 不会被看到)
    private func refreshMenuBar() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            p.arguments = ["Dock"]
            try? p.run(); p.waitUntilExit()
            NSLog("AS tint refreshed menu bar (Dock reloaded)")
        }
    }

    func adoptExisting() { active = true; NSLog("AS tint adopted existing") }

    func restoreIfNeeded() {
        if restoreIndexFromBackup() {
            UserDefaults.standard.removeObject(forKey: key)
            active = false
            refreshMenuBar()
            return
        }
        // 没有可靠备份: 不动壁纸(旧版本记录的原壁纸地址不可信)
        UserDefaults.standard.removeObject(forKey: key)
        active = false
        NSLog("AS tint: no backup, wallpaper left untouched")
        return
        guard let saved = UserDefaults.standard.dictionary(forKey: key) as? [String: String] else { return }
        for s in NSScreen.screens {
            if let str = saved[screenId(s)], let url = URL(string: str) {
                do { try NSWorkspace.shared.setDesktopImageURL(url, for: s, options: [:]) }
                catch { NSLog("AS tint restore error: \(error)") }
            }
        }
        UserDefaults.standard.removeObject(forKey: key)
        active = false
        NSLog("AS tint restored")
    }

    private func saveOriginals() {
        var saved = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
        for s in NSScreen.screens {
            guard saved[screenId(s)] == nil, let u = NSWorkspace.shared.desktopImageURL(for: s),
                  !u.path.hasPrefix(dir.path) else { continue }
            saved[screenId(s)] = u.absoluteString
        }
        UserDefaults.standard.set(saved, forKey: key)
    }

    /// 用给定的 3x3 颜色渲染与画面一致的暗色渐变并设为壁纸
    func apply(colors: [Color], darken: Double) {
        backupIndexIfNeeded()
        // 没有备份就不替换壁纸, 避免之后无法还原
        guard FileManager.default.fileExists(atPath: backupURL.path) else {
            NSLog("AS tint: no wallpaper backup; not replacing")
            return
        }
        saveOriginals()
        for s in NSScreen.screens {
            let size = CGSize(width: 480, height: 300)
            let view = ZStack {
                MeshGradient(width: 3, height: 3, points: [
                    [0, 0], [0.5, 0], [1, 0], [0, 0.5], [0.5, 0.5], [1, 0.5], [0, 1], [0.5, 1], [1, 1]
                ], colors: colors.count == 9 ? colors : Array(repeating: Color(white: 0.1), count: 9))
                Color.black.opacity(darken)
                LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 70).frame(maxHeight: .infinity, alignment: .top)
            }.frame(width: size.width, height: size.height)
            let r = ImageRenderer(content: view)
            r.scale = 1
            guard let cg = r.cgImage,
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
                NSLog("AS tint render failed"); continue
            }
            counter += 1
            let f = dir.appendingPathComponent("tint-\(Int(Date().timeIntervalSince1970))-\(counter).png")
            try? png.write(to: f)
            do {
                try NSWorkspace.shared.setDesktopImageURL(f, for: s, options: [.imageScaling: NSImageScaling.scaleAxesIndependently.rawValue,
                                                                              .allowClipping: false])
                active = true
                refreshMenuBar()
                NSLog("AS tint applied \(f.lastPathComponent) back=\(NSWorkspace.shared.desktopImageURL(for: s)?.lastPathComponent ?? "nil")")
            } catch { NSLog("AS tint set error: \(error)") }
        }
        // 清理旧文件
        let fs = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for u in fs.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).dropFirst(3) { try? FileManager.default.removeItem(at: u) }
    }
}
