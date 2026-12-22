import SwiftUI
import AppKit

/// 菜单栏背景由系统用桌面壁纸绘制。这里把系统壁纸换成与当前画面同色的渐变图, 菜单栏就会跟着变色。
/// 原壁纸配置在替换前整份备份到 wallpaper-backup/Index.plist, 关闭或退出时还原。
/// 只有当前壁纸仍是我们的图时才还原备份, 避免把用户后来自己改的壁纸覆盖掉。
@MainActor
final class MenuBarTint {
    private let key = "originalWallpapers"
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
    /// 注意不能只看顶层 Displays: 实际生效的壁纸可能在 Spaces/<uuid>/Displays/... 下, 漏掉会误判成"没换过",
    /// 进而把已经被替换的配置当成原壁纸覆盖进备份。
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

    /// 当前桌面(任意位置)是否正在使用我们生成的渐变图
    func currentIsTinted() -> Bool {
        guard let d = readIndex() else { return false }
        return Self.containsTint(d)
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

    /// 系统重置壁纸后可能写出一份只有默认 provider 的极简 Index(Spaces/Displays 为空, AllSpacesAndDisplays 引用系统默认图)。
    /// 这种配置看起来“结构完整”, 但用它覆盖备份会让用户原来的壁纸配置永久丢失, 所以只允许在没有任何可用备份时采用它。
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

    /// 当前壁纸不是我们换上的时, 备份最新配置(每次都刷新, 避免备份过期)
    private func backupIndexIfNeeded() {
        guard !currentIsTinted(), let data = try? Data(contentsOf: indexURL), Self.isUsableIndex(data) else { return }
        // 系统把壁纸重置成默认配置时不要覆盖已有的正常备份, 否则之后无法还原用户原来的壁纸
        if Self.isDegenerateIndex(data),
           let old = try? Data(contentsOf: backupURL), Self.isUsableIndex(old), !Self.isDegenerateIndex(old) {
            NSLog("AS tint: current Index is a system default reset; keeping existing backup")
            return
        }
        do {
            try data.write(to: backupURL, options: .atomic)
            NSLog("AS tint backed up Index.plist (\(data.count) bytes)")
        } catch { NSLog("AS tint backup error: \(error)") }
    }

    private func restoreIndexFromBackup() -> Bool {
        guard let data = try? Data(contentsOf: backupURL) else { return false }
        // 备份本身若已包含染色图引用, 还原它没有意义且会继续留着坏配置;
        // 备份若是系统重置后的极简默认配置, 说明真正的原壁纸配置已经丢了, 还原前提醒日志便于排查
        guard Self.isUsableIndex(data) else {
            NSLog("AS tint: backup contains tinted state, refuse to restore")
            return false
        }
        if Self.isDegenerateIndex(data) {
            NSLog("AS tint: backup is a system default/reset config, restoring it may not be the user's original wallpaper")
        }
        do { try data.write(to: indexURL, options: .atomic) } catch { NSLog("AS tint index restore error: \(error)"); return false }
        restartWallpaperAgent()
        NSLog("AS tint restored Index.plist from backup, WallpaperAgent restarted")
        return true
    }

    private func restartWallpaperAgent() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        p.arguments = ["WallpaperAgent"]
        try? p.run(); p.waitUntilExit()
    }

    /// 当前显示的桌面是否使用我们生成的深色壁纸
    func currentSpaceIsTinted() -> Bool {
        guard let s = NSScreen.main ?? NSScreen.screens.first,
              let u = NSWorkspace.shared.desktopImageURL(for: s) else { return false }
        return u.path.contains(Self.tintMarker)
    }

    private static func tintFileIn(_ desktop: [String: Any]) -> String? {
        var name: String?
        func walk(_ any: Any) {
            if let s = any as? String {
                if s.contains(tintMarker), let n = s.split(separator: "/").last { name = String(n) }
            } else if let a = any as? [Any] { a.forEach(walk) }
            else if let dict = any as? [String: Any] { dict.values.forEach(walk) }
        }
        walk(desktop)
        return name
    }

    /// 收集配置里所有真正保存桌面壁纸的位置: 每个 Space 的 Default / Displays、顶层 Displays、SystemDefault。
    /// 系统在锁屏/解锁、切换 Space、新建 Space 时可能只改写其中某一处。
    private static func collectDesktops(_ d: [String: Any]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        if let spaces = d["Spaces"] as? [String: Any] {
            for (_, raw) in spaces {
                guard let s = raw as? [String: Any] else { continue }
                if let def = s["Default"] as? [String: Any], let des = def["Desktop"] as? [String: Any] { out.append(des) }
                if let disps = s["Displays"] as? [String: Any] {
                    for (_, rawD) in disps {
                        if let dv = rawD as? [String: Any], let des = dv["Desktop"] as? [String: Any] { out.append(des) }
                    }
                }
            }
        }
        if let disps = d["Displays"] as? [String: Any] {
            for (_, rawD) in disps {
                if let dv = rawD as? [String: Any], let des = dv["Desktop"] as? [String: Any] { out.append(des) }
            }
        }
        if let sd = d["SystemDefault"] as? [String: Any], let des = sd["Desktop"] as? [String: Any] { out.append(des) }
        return out
    }

    /// 在所有位置中取最新的一张染色桌面配置作为模板
    private func tintedDesktopTemplate() -> [String: Any]? {
        guard let d = readIndex() else { return nil }
        var best: (name: String, desktop: [String: Any])?
        for des in Self.collectDesktops(d) {
            guard let n = Self.tintFileIn(des) else { continue }
            if best == nil || n > best!.name { best = (n, des) }
        }
        return best?.desktop
    }

    /// 壁纸配置里是否还存在可用的染色模板(系统还原后这里会变成 false)
    func hasTintTemplate() -> Bool {
        tintedDesktopTemplate() != nil
    }

    /// 配置内所有桌面位置是否都指向同一张染色图(任意一处被系统还原成原壁纸都会返回 false)
    func isConfigFullyTinted() -> Bool {
        guard let d = readIndex(), let template = tintedDesktopTemplate(), let name = Self.tintFileIn(template) else { return false }
        let desktops = Self.collectDesktops(d)
        guard !desktops.isEmpty else { return false }
        return desktops.allSatisfy { Self.tintFileIn($0) == name }
    }

    /// 当前实际桌面与壁纸配置都处于染色状态; 任意一项不满足都需要修复
    func isHealthy() -> Bool {
        currentSpaceIsTinted() && isConfigFullyTinted()
    }

    /// 把同一张深色桌面复制到所有 Space / 显示器 / 默认桌面(每台显示器)。
    /// 系统按 Space 分别保存壁纸，NSWorkspace 只改当前 Space；锁屏解锁后也可能把某处改回原壁纸。
    @discardableResult
    private func syncAllSpaces(template: [String: Any]) -> Bool {
        guard let newName = Self.tintFileIn(template) else { return false }
        guard let d = readIndex() else { return false }
        var out = d
        var changed = false

        if var spaces = out["Spaces"] as? [String: Any] {
            for (sid, raw) in spaces {
                guard var s = raw as? [String: Any] else { continue }
                if var def = s["Default"] as? [String: Any], let des = def["Desktop"] as? [String: Any],
                   Self.tintFileIn(des) != newName {
                    def["Desktop"] = template
                    s["Default"] = def
                    changed = true
                }
                if var disps = s["Displays"] as? [String: Any] {
                    for (did, rawD) in disps {
                        guard var dv = rawD as? [String: Any], let des = dv["Desktop"] as? [String: Any],
                              Self.tintFileIn(des) != newName else { continue }
                        dv["Desktop"] = template
                        disps[did] = dv
                        changed = true
                    }
                    s["Displays"] = disps
                }
                spaces[sid] = s
            }
            out["Spaces"] = spaces
        }
        if var disps = out["Displays"] as? [String: Any] {
            for (did, rawD) in disps {
                guard var dv = rawD as? [String: Any], let des = dv["Desktop"] as? [String: Any],
                      Self.tintFileIn(des) != newName else { continue }
                dv["Desktop"] = template
                disps[did] = dv
                changed = true
            }
            out["Displays"] = disps
        }
        if var sd = out["SystemDefault"] as? [String: Any], let des = sd["Desktop"] as? [String: Any],
           Self.tintFileIn(des) != newName {
            sd["Desktop"] = template
            out["SystemDefault"] = sd
            changed = true
        }

        guard changed else { return true }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: out, format: .binary, options: 0) else { return false }
        do { try data.write(to: indexURL, options: .atomic) } catch {
            NSLog("AS tint spaces write error: \(error)"); return false
        }
        restartWallpaperAgent()
        NSLog("AS tint synced all desktops to \(newName)")
        return true
    }

    /// 当前处于桌面层时调用：确保所有 Space / 显示器都用最新的深色壁纸。
    /// 返回 false 表示配置里已经找不到染色模板(被系统还原了)或写入失败，调用方需要重新 apply。
    @discardableResult
    func ensureAllSpacesTinted() -> Bool {
        guard let template = tintedDesktopTemplate() else { return false }
        _ = syncAllSpaces(template: template)
        return isConfigFullyTinted()
    }

    var needsRestore: Bool { active || currentIsTinted() }

    func adoptExisting() { active = true; NSLog("AS tint adopted existing") }

    func restoreIfNeeded() {
        // 当前壁纸已经不是我们的图(用户自己换了壁纸, 或系统在锁屏期间已改回原壁纸): 不动它, 只结束染色状态。
        // 注意不要顺手删掉备份: 解锁后重新染色需要靠它与原壁纸配置来兜底, 下次 apply 时会在未染色状态自动刷新。
        guard currentIsTinted() else {
            if active { NSLog("AS tint: wallpaper already restored, keep backup for later") }
            active = false
            return
        }
        // 没有可靠备份就不动壁纸, 避免把系统配置写坏
        guard restoreIndexFromBackup() else {
            active = false
            NSLog("AS tint: no valid backup, wallpaper left untouched")
            return
        }
        active = false
    }

    /// 用给定的 3x3 颜色渲染与画面一致的暗色渐变并设为壁纸
    func apply(colors: [Color], darken: Double) {
        backupIndexIfNeeded()
        // 没有可用的(未染色)备份就不替换壁纸, 避免之后无法还原
        guard let backupData = try? Data(contentsOf: backupURL), Self.isUsableIndex(backupData) else {
            NSLog("AS tint: no usable wallpaper backup; not replacing")
            return
        }
        // 锁屏/刚唤醒时屏幕列表可能为空, 等下一次兜底重试
        let screens = NSScreen.screens
        guard !screens.isEmpty else { NSLog("AS tint: no screens, retry later"); return }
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
            let f = dir.appendingPathComponent("tint-\(Int(Date().timeIntervalSince1970))-\(counter).png")
            try? png.write(to: f)
            do {
                try NSWorkspace.shared.setDesktopImageURL(f, for: s, options: [.imageScaling: NSImageScaling.scaleAxesIndependently.rawValue,
                                                                              .allowClipping: false])
                active = true
                NSLog("AS tint applied \(f.lastPathComponent) back=\(NSWorkspace.shared.desktopImageURL(for: s)?.lastPathComponent ?? "nil")")
            } catch { NSLog("AS tint set error: \(error)") }
        }
        // 其它 Space / 显示器 / SystemDefault 也换成这张图；setDesktopImageURL 是异步写入, 这里先同步一次, 之后由定时检查补齐
        if let template = tintedDesktopTemplate() { _ = syncAllSpaces(template: template) }
        // 清理旧文件(保留最近 3 个, 且绝不删除仍被系统壁纸配置引用的文件)
        let referenced = referencedTintFiles()
        let fs = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for u in fs.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).dropFirst(3)
        where !referenced.contains(u.lastPathComponent) {
            try? FileManager.default.removeItem(at: u)
        }
    }
}
