import SwiftUI
import AppKit

/// 菜单栏背景由系统用桌面壁纸绘制。这里把系统壁纸换成与当前画面同色的渐变图, 菜单栏就会跟着变色。
/// 原壁纸配置在替换前整份备份到 wallpaper-backup/Index.plist, 锁屏、关闭或退出时还原。
/// 只有当前壁纸仍是我们的图时才还原备份, 避免把用户后来自己改的壁纸覆盖掉。
///
/// 只通过公开的 NSWorkspace.setDesktopImageURL 去设置深色壁纸, 不手工改写 Index.plist 去“伪造”染色配置:
/// 手工改配置再重启 WallpaperAgent 容易和系统自己的写入竞争, 出现配置已指向染色图、实际画面却还是原壁纸的“假染色”。
@MainActor
final class MenuBarTint {
    private let dir = Dirs.make(.cachesDirectory, "menubar")
    private var counter = 0
    private(set) var active = false

    // 整份系统壁纸配置的备份(任何类型的壁纸都能原样还原)
    private let indexURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
    private let backupURL = Dirs.make(.applicationSupportDirectory, "wallpaper-backup").appendingPathComponent("Index.plist")

    private static let tintMarker = "AlbumSaver/menubar"

    private func readIndex() -> [String: Any]? {
        guard let data = try? Data(contentsOf: indexURL),
              let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return d
    }

    /// 递归查找 plist 中是否还有指向我们生成图片的引用。
    /// 实际生效的壁纸可能在 Spaces/<uuid>/... 下, 不能只看顶层 Displays。
    private static func containsTint(_ any: Any) -> Bool {
        if let s = any as? String { return s.contains(tintMarker) }
        if let arr = any as? [Any] { return arr.contains { containsTint($0) } }
        if let dict = any as? [String: Any] { return dict.values.contains { containsTint($0) } }
        return false
    }

    /// 可用作备份/还原的配置: 结构完整且不含我们的染色图引用
    private static func isUsableIndex(_ data: Data) -> Bool {
        guard let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
        guard d["Displays"] != nil || d["Spaces"] != nil || d["AllSpacesAndDisplays"] != nil else { return false }
        return !containsTint(d)
    }

    /// 系统重置壁纸后可能写出一份只有默认 provider 的极简 Index。用它覆盖已有的正常备份会让原壁纸配置丢失。
    private static func isDegenerateIndex(_ data: Data) -> Bool {
        guard let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return true }
        if let spaces = d["Spaces"] as? [String: Any], !spaces.isEmpty { return false }
        if let disps = d["Displays"] as? [String: Any], !disps.isEmpty { return false }
        func hasCustomChoice(_ raw: Any?) -> Bool {
            guard let dict = raw as? [String: Any],
                  let content = dict["Content"] as? [String: Any],
                  let choices = content["Choices"] as? [[String: Any]] else { return false }
            return choices.contains { choice in
                let provider = choice["Provider"] as? String ?? ""
                if provider != "default" { return true }
                if let files = choice["Files"] as? [Any], !files.isEmpty { return true }
                if let cfg = choice["Configuration"] as? Data, !cfg.isEmpty { return true }
                return false
            }
        }
        return !hasCustomChoice(d["AllSpacesAndDisplays"]) && !hasCustomChoice(d["SystemDefault"])
    }

    /// 当前壁纸配置(任意位置)是否正在使用我们生成的渐变图
    func currentIsTinted() -> Bool {
        guard let d = readIndex() else { return false }
        return Self.containsTint(d)
    }

    /// 当前屏幕实际桌面是否使用我们生成的深色壁纸
    func currentSpaceIsTinted() -> Bool {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return false }
        return screens.allSatisfy { s in
            NSWorkspace.shared.desktopImageURL(for: s)?.path.contains(Self.tintMarker) ?? false
        }
    }

    /// 当前屏幕实际桌面与记录状态都还是染色图
    func isHealthy() -> Bool {
        active && currentSpaceIsTinted()
    }

    /// 当前壁纸配置仍引用着的 tint 文件名, 清理缓存时不能删这些文件
    private func referencedTintFiles() -> Set<String> {
        guard let d = readIndex() else { return [] }
        var names = Set<String>()
        func walk(_ any: Any) {
            if let s = any as? String {
                if s.contains(Self.tintMarker), let n = s.split(separator: "/").last { names.insert(String(n)) }
            } else if let a = any as? [Any] {
                a.forEach(walk)
            } else if let dict = any as? [String: Any] {
                dict.values.forEach(walk)
            }
        }
        walk(d)
        return names
    }

    /// 当前壁纸不是我们换上的时, 备份最新配置(每次都刷新, 避免备份过期)
    private func backupIndexIfNeeded() {
        guard !currentIsTinted(), let data = try? Data(contentsOf: indexURL), Self.isUsableIndex(data) else { return }
        // 系统把壁纸重置成默认配置时不要覆盖已有的正常备份
        if Self.isDegenerateIndex(data),
           let old = try? Data(contentsOf: backupURL), Self.isUsableIndex(old), !Self.isDegenerateIndex(old) {
            NSLog("AS tint: current Index is a system default reset; keeping existing backup")
            TintLog.write("backup skipped: current Index degenerate, keep existing backup (\(old.count)B)")
            return
        }
        do {
            try data.write(to: backupURL, options: .atomic)
            NSLog("AS tint backed up Index.plist (\(data.count) bytes)")
            TintLog.write("backup saved \(data.count)B")
        } catch { NSLog("AS tint backup error: \(error)"); TintLog.write("backup error: \(error)") }
    }

    private func restoreIndexFromBackup() -> Bool {
        guard let data = try? Data(contentsOf: backupURL) else {
            TintLog.write("restore failed: no backup file")
            return false
        }
        guard Self.isUsableIndex(data) else {
            NSLog("AS tint: backup contains tinted state, refuse to restore")
            TintLog.write("restore refused: backup contains tint (\(data.count)B)")
            return false
        }
        if Self.isDegenerateIndex(data) {
            NSLog("AS tint: backup is a system default/reset config, restoring it may not be the user's original wallpaper")
        }
        do { try data.write(to: indexURL, options: .atomic) } catch { NSLog("AS tint index restore error: \(error)"); TintLog.write("restore write error: \(error)"); return false }
        restartWallpaperAgent()
        NSLog("AS tint restored Index.plist from backup, WallpaperAgent restarted")
        TintLog.write("restored original Index from backup (\(data.count)B), WallpaperAgent restarted")
        return true
    }

    private func restartWallpaperAgent() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        p.arguments = ["WallpaperAgent"]
        try? p.run(); p.waitUntilExit()
    }

    var needsRestore: Bool { active || currentIsTinted() }

    func adoptExisting() { active = true; NSLog("AS tint adopted existing") }

    func restoreIfNeeded() {
        // 当前壁纸已经不是我们的图(用户自己换了壁纸, 或系统在锁屏期间已改回原壁纸): 不动它, 只结束染色状态。
        // 备份保留, 之后重新染色或退出时仍可用来兜底。
        guard currentIsTinted() else {
            if active {
                NSLog("AS tint: wallpaper already restored, keep backup for later")
                TintLog.write("restore skipped: config already original (keep backup)")
            }
            active = false
            return
        }
        guard restoreIndexFromBackup() else {
            active = false
            NSLog("AS tint: no valid backup, wallpaper left untouched")
            return
        }
        active = false
    }

    /// 用给定的 3x3 颜色渲染与画面一致的暗色渐变并设为壁纸; 返回是否至少有一个屏幕设置成功
    @discardableResult
    func apply(colors: [Color], darken: Double) -> Bool {
        let screens = NSScreen.screens
        TintLog.write("apply begin screens=\(screens.count) active=\(active) currentIsTinted=\(currentIsTinted())")
        backupIndexIfNeeded()
        // 没有可用的(未染色)备份就不替换壁纸, 避免之后无法还原
        guard let backupData = try? Data(contentsOf: backupURL), Self.isUsableIndex(backupData) else {
            NSLog("AS tint: no usable wallpaper backup; not replacing")
            TintLog.write("apply aborted: no usable backup")
            return false
        }
        // 锁屏/刚唤醒时屏幕列表可能为空, 等下一次兜底重试
        guard !screens.isEmpty else { NSLog("AS tint: no screens, retry later"); TintLog.write("apply aborted: no screens"); return false }
        var appliedAny = false
        for s in screens {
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
            // 每次都用新的文件名: 系统会忽略“设置为同一个 URL”的请求, 复用文件名会导致界面不刷新
            let f = dir.appendingPathComponent("tint-\(Int(Date().timeIntervalSince1970))-\(counter).png")
            try? png.write(to: f)
            do {
                try NSWorkspace.shared.setDesktopImageURL(f, for: s, options: [.imageScaling: NSImageScaling.scaleAxesIndependently.rawValue,
                                                                              .allowClipping: false])
                active = true
                appliedAny = true
                NSLog("AS tint applied \(f.lastPathComponent) back=\(NSWorkspace.shared.desktopImageURL(for: s)?.lastPathComponent ?? "nil")")
                TintLog.write("apply ok \(f.lastPathComponent) screen=\(s.frame) readback=\(NSWorkspace.shared.desktopImageURL(for: s)?.lastPathComponent ?? "nil")")
            } catch {
                NSLog("AS tint set error: \(error)")
                TintLog.write("apply error screen=\(s.frame): \(error.localizedDescription)")
            }
        }
        // 清理旧文件(保留最近 3 个, 且绝不删除仍被系统壁纸配置引用的文件)
        let referenced = referencedTintFiles()
        let fs = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for u in fs.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).dropFirst(3)
        where !referenced.contains(u.lastPathComponent) {
            try? FileManager.default.removeItem(at: u)
        }
        TintLog.write("apply end appliedAny=\(appliedAny) active=\(active) configTinted=\(currentIsTinted())")
        return appliedAny
    }
}
