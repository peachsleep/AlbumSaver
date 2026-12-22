import SwiftUI
import AppKit

/// 菜单栏背景由系统用桌面壁纸顶部颜色绘制。这里把系统壁纸换成深色渐变图, 菜单栏就会跟着变深。
/// 原壁纸配置在替换前整份备份到 wallpaper-backup/Index.plist, 锁屏、关闭或退出时还原。
/// 只有当前壁纸仍是我们的图时才还原备份, 避免把用户后来自己改的壁纸覆盖掉。
///
/// 关键: macOS 按“Space”分别保存壁纸, 菜单栏颜色也按 Space 各自采样。NSWorkspace.setDesktopImageURL 只改
/// “调用进程所在的当前 Space”, 其它 Space 仍是原壁纸。所以设置当前 Space 后还要把这份染色配置铺到所有 Space
/// (改写 Index.plist 里其它 Space 的 Desktop + 重启 WallpaperAgent), 否则锁屏/解锁、切换桌面后菜单栏会
/// 按别的 Space 的原壁纸着色(浅色)。为避免“配置指向染色图、画面却还是原图”的假染色, 多 Space 同步放在
/// 当前 Space 写入落盘之后延迟执行, 且只改非染色的 Space、保留当前 Space 不动。
///
/// 锁屏时先用记录下来的原壁纸图片把当前桌面换回原图(锁屏界面直接使用桌面壁纸), 解锁后再换回深色图并再次同步所有 Space。
@MainActor
final class MenuBarTint {
    private let dir = Dirs.make(.cachesDirectory, "menubar")
    private var counter = 0
    private(set) var active = false
    /// 锁屏时用公开接口换回了原壁纸图片(还没恢复完整原配置)
    private(set) var lockRestored = false

    /// 多 Space 同步任务与节流: setDesktopImageURL 只改当前 Space,
    /// 其余 Space 需要把染色配置铺过去, 否则锁屏/解锁后菜单栏会按别的 Space 的原壁纸着色。
    private var syncTask: Task<Void, Never>?
    private var lastSyncAt = Date.distantPast

    // 整份系统壁纸配置的备份(任何类型的壁纸都能原样还原)
    private let indexURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
    private let backupDir = Dirs.make(.applicationSupportDirectory, "wallpaper-backup")
    private var backupURL: URL { backupDir.appendingPathComponent("Index.plist") }
    /// 替换前各显示器的原壁纸文件(锁屏时用它换回原壁纸, 走公开接口)
    private var originalImagesURL: URL { backupDir.appendingPathComponent("original-images.plist") }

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

    private static func collectFileStrings(_ any: Any, into out: inout [String]) {
        if let s = any as? String {
            if s.hasPrefix("file://") { out.append(s) }
        } else if let arr = any as? [Any] {
            arr.forEach { collectFileStrings($0, into: &out) }
        } else if let dict = any as? [String: Any] {
            dict.values.forEach { collectFileStrings($0, into: &out) }
        }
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

    // MARK: - 原壁纸图片记录

    private func displayID(_ s: NSScreen) -> String {
        (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.stringValue
            ?? "\(Int(s.frame.width))x\(Int(s.frame.height))"
    }

    private func loadOriginalImages() -> [String: String] {
        guard let d = try? Data(contentsOf: originalImagesURL),
              let dict = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: String] else { return [:] }
        return dict
    }

    private func saveOriginalImages(_ dict: [String: String]) {
        if let d = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) {
            try? d.write(to: originalImagesURL, options: .atomic)
        }
    }

    /// 替换前记录每个显示器当前原壁纸的图片文件路径, 锁屏时用它把锁屏界面换回原壁纸
    private func recordOriginalImages() {
        var dict = loadOriginalImages()
        var changed = false
        for s in NSScreen.screens {
            guard let u = NSWorkspace.shared.desktopImageURL(for: s), !u.path.contains(Self.tintMarker) else { continue }
            let id = displayID(s)
            if dict[id] != u.absoluteString { dict[id] = u.absoluteString; changed = true }
        }
        if changed {
            saveOriginalImages(dict)
            TintLog.write("recorded original images \(dict)")
        }
    }

    /// 找到可用于锁屏还原的原壁纸文件: 优先用记录下来的路径; 没有记录时从备份配置里找第一个非染色的图片文件
    private func originalImageURLs(for screens: [NSScreen]) -> [URL]? {
        let dict = loadOriginalImages()
        var urls: [URL] = []
        for s in screens {
            let str = dict[displayID(s)] ?? (dict.count == 1 ? dict.values.first : nil)
            guard let str, let u = URL(string: str), !u.path.contains(Self.tintMarker),
                  FileManager.default.fileExists(atPath: u.path) else { return nil }
            urls.append(u)
        }
        if urls.count == screens.count, !urls.isEmpty { return urls }
        // 没有记录(例如沿用了上次异常退出的染色状态): 从备份配置里找原壁纸文件
        if let data = try? Data(contentsOf: backupURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) {
            var files: [String] = []
            Self.collectFileStrings(plist, into: &files)
            for f in files where !f.contains(Self.tintMarker) {
                if let u = URL(string: f), FileManager.default.fileExists(atPath: u.path) {
                    return Array(repeating: u, count: screens.count)
                }
            }
        }
        return nil
    }

    /// 是否有可用于锁屏还原的原壁纸文件
    func canRestoreOriginal() -> Bool {
        if loadOriginalImages().isEmpty {
            // 允许从备份配置里找
            if let data = try? Data(contentsOf: backupURL),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) {
                var files: [String] = []
                Self.collectFileStrings(plist, into: &files)
                return files.contains { !$0.contains(Self.tintMarker) && (URL(string: $0).map { FileManager.default.fileExists(atPath: $0.path) } ?? false) }
            }
            return false
        }
        return true
    }

    /// 用公开接口把当前桌面换回原壁纸图片。
    /// - Parameter forLock: true 表示锁屏还原(结束染色状态, 之后解锁再重新染色);
    ///   false 表示解锁后刷新菜单栏样式用的短暂过渡(保持染色状态)。
    /// 返回是否成功设置了所有屏幕。
    @discardableResult
    func restoreOriginalImage(forLock: Bool = true) -> Bool {
        let screens = NSScreen.screens
        guard !screens.isEmpty, let urls = originalImageURLs(for: screens), urls.count == screens.count else {
            TintLog.write("restoreOriginalImage: no original image available (saved=\(loadOriginalImages().count))")
            return false
        }
        for (s, u) in zip(screens, urls) {
            do {
                try NSWorkspace.shared.setDesktopImageURL(u, for: s, options: [.imageScaling: NSImageScaling.scaleAxesIndependently.rawValue,
                                                                              .allowClipping: false])
                TintLog.write("restoreOriginalImage ok \(u.lastPathComponent) screen=\(s.frame)")
            } catch {
                TintLog.write("restoreOriginalImage error: \(error.localizedDescription)")
                return false
            }
        }
        if forLock {
            active = false
            lockRestored = true
        }
        return true
    }

    /// 当前桌面是否正是我们用公开接口换回的“原壁纸图片”
    private func currentIsOurRestoredOriginal() -> Bool {
        let screens = NSScreen.screens
        guard !screens.isEmpty, let urls = originalImageURLs(for: screens), urls.count == screens.count else { return false }
        return zip(screens, urls).allSatisfy { s, u in
            NSWorkspace.shared.desktopImageURL(for: s)?.absoluteString == u.absoluteString
        }
    }

    // MARK: - 备份与还原

    /// 当前壁纸不是我们换上的时, 备份最新配置(每次都刷新, 避免备份过期)
    private func backupIndexIfNeeded() {
        // 锁屏还原期间/刷新菜单栏的短暂过渡期间, 保持已保存的原始备份不被覆盖
        if lockRestored { return }
        guard !currentIsTinted(), let data = try? Data(contentsOf: indexURL), Self.isUsableIndex(data) else { return }
        // 系统把壁纸重置成默认配置时不要覆盖已有的正常备份
        if Self.isDegenerateIndex(data),
           let old = try? Data(contentsOf: backupURL), Self.isUsableIndex(old), !Self.isDegenerateIndex(old) {
            NSLog("AS tint: current Index is a system default reset; keeping existing backup")
            TintLog.write("backup skipped: current Index degenerate, keep existing backup (\(old.count)B)")
            return
        }
        // 原来备份的是自定义图片壁纸, 现在系统配置里却完全没有任何图片引用(系统重置成了默认纯色壁纸): 保留原备份
        if let old = try? Data(contentsOf: backupURL), Self.isUsableIndex(old) {
            var oldFiles: [String] = []
            if let op = try? PropertyListSerialization.propertyList(from: old, format: nil) { Self.collectFileStrings(op, into: &oldFiles) }
            var newFiles: [String] = []
            if let np = try? PropertyListSerialization.propertyList(from: data, format: nil) { Self.collectFileStrings(np, into: &newFiles) }
            if !oldFiles.isEmpty && newFiles.isEmpty {
                TintLog.write("backup skipped: current Index has no image wallpaper, keep existing backup (\(old.count)B)")
                return
            }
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

    // MARK: - 多 Space 同步

    /// 在一份 Desktop 配置里找到我们生成的染色文件名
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

    /// 在所有 Space 中取最新的一张染色桌面配置作为模板。
    /// 系统把壁纸按 Space 分别保存在 Spaces/<uuid>/Default/Desktop 与 Spaces/<uuid>/Displays/<id>/Desktop。
    private func tintedDesktopTemplate() -> [String: Any]? {
        guard let d = readIndex(), let spaces = d["Spaces"] as? [String: Any] else { return nil }
        var best: (name: String, desktop: [String: Any])?
        func consider(_ des: [String: Any]) {
            guard let n = Self.tintFileIn(des) else { return }
            if best == nil || n > best!.name { best = (n, des) }
        }
        for (_, raw) in spaces {
            guard let s = raw as? [String: Any] else { continue }
            if let disps = s["Displays"] as? [String: Any] {
                for (_, rawD) in disps {
                    if let dv = rawD as? [String: Any], let des = dv["Desktop"] as? [String: Any] { consider(des) }
                }
            }
            if let def = s["Default"] as? [String: Any], let des = def["Desktop"] as? [String: Any] { consider(des) }
        }
        return best?.desktop
    }

    /// 把同一张深色桌面复制到所有 Space。NSWorkspace 只改当前 Space, 不补齐的话,
    /// 锁屏/解锁、切换桌面、系统新建 Space 之后, 菜单栏就会按那个 Space 的原壁纸着色(浅色)。
    /// 这里只改写仍不是染色图的 Space, 保留当前 Space(已由 setDesktopImageURL 正确设置)不动。
    @discardableResult
    private func syncAllSpaces(template: [String: Any]) -> Bool {
        guard let newName = Self.tintFileIn(template) else { return false }
        guard let d = readIndex(), var spaces = d["Spaces"] as? [String: Any] else { return false }
        var changed = false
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
        guard changed else { return false }
        var out = d
        out["Spaces"] = spaces
        guard let data = try? PropertyListSerialization.data(fromPropertyList: out, format: .binary, options: 0) else { return false }
        do { try data.write(to: indexURL, options: .atomic) } catch {
            NSLog("AS tint spaces write error: \(error)")
            TintLog.write("syncAllSpaces write error: \(error.localizedDescription)")
            return false
        }
        restartWallpaperAgent()
        NSLog("AS tint synced all spaces to \(newName)")
        TintLog.write("syncAllSpaces ok -> \(newName)")
        return true
    }

    /// apply 成功后延迟一点再同步其它 Space: 等系统把当前 Space 的写入落盘,
    /// 避免读到旧配置、用过期模板覆盖其它 Space 造成“假染色”(配置指向染色图但画面仍是原壁纸)。
    func scheduleAllSpacesSync() {
        guard active else { return }
        syncTask?.cancel()
        syncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self, self.active else { return }
            guard self.currentSpaceIsTinted() else {
                TintLog.write("syncAllSpaces skipped: current space not tinted")
                return
            }
            // 节流: 解锁后的多次重试会反复换新文件名, 不必每次都重启 WallpaperAgent
            guard Date().timeIntervalSince(self.lastSyncAt) >= 15 else { return }
            guard let template = self.tintedDesktopTemplate() else {
                TintLog.write("syncAllSpaces skipped: no tinted template")
                return
            }
            if self.syncAllSpaces(template: template) {
                self.lastSyncAt = Date()
            }
        }
    }

    var needsRestore: Bool { active || currentIsTinted() }

    func adoptExisting() { active = true; NSLog("AS tint adopted existing") }

    func restoreIfNeeded() {
        // 当前壁纸已经不是我们的图(锁屏时用公开接口换回了原图, 或用户自己换了壁纸, 或系统在锁屏期间已改回原壁纸): 不再替换
        if !currentIsTinted() {
            // 锁屏时用公开接口换回的是“原壁纸图片”, 画面已经恢复; 退出/隐藏桌面层时再把完整原配置(保留动态壁纸设置)写回去
            if lockRestored {
                if currentIsOurRestoredOriginal(),
                   let old = try? Data(contentsOf: backupURL), Self.isUsableIndex(old) {
                    _ = restoreIndexFromBackup()
                    TintLog.write("restoreIfNeeded: restored full original config from backup after lock-restore")
                }
                lockRestored = false
            }
            if active {
                NSLog("AS tint: wallpaper already restored, keep backup for later")
                TintLog.write("restore skipped: config already original (keep backup)")
            }
            active = false
            return
        }
        // 当前壁纸仍是我们的染色图: 用备份配置还原
        lockRestored = false
        guard restoreIndexFromBackup() else {
            active = false
            NSLog("AS tint: no valid backup, wallpaper left untouched")
            return
        }
        active = false
    }

    /// 系统没接受公开接口的锁屏还原时(锁屏瞬间被忽略), 用备份配置强制还原
    func forceRestoreFromBackup() {
        guard restoreIndexFromBackup() else {
            active = false
            lockRestored = false
            return
        }
        active = false
        lockRestored = false
    }

    /// 用给定的 3x3 颜色渲染与画面一致的暗色渐变并设为壁纸; 返回是否至少有一个屏幕设置成功
    /// - Parameter refreshBackup: false 用于解锁后刷新菜单栏样式的短暂过渡(原图→深色), 期间不刷新原始备份
    @discardableResult
    func apply(colors: [Color], darken: Double, refreshBackup: Bool = true) -> Bool {
        let screens = NSScreen.screens
        TintLog.write("apply begin screens=\(screens.count) active=\(active) currentIsTinted=\(currentIsTinted())")
        guard !screens.isEmpty else { NSLog("AS tint: no screens, retry later"); TintLog.write("apply aborted: no screens"); return false }
        if refreshBackup {
            backupIndexIfNeeded()
            lockRestored = false
            recordOriginalImages()
        }
        // 没有可用的(未染色)备份就不替换壁纸, 避免之后无法还原
        guard let backupData = try? Data(contentsOf: backupURL), Self.isUsableIndex(backupData) else {
            NSLog("AS tint: no usable wallpaper backup; not replacing")
            TintLog.write("apply aborted: no usable backup")
            return false
        }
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
        if appliedAny { scheduleAllSpacesSync() }
        TintLog.write("apply end appliedAny=\(appliedAny) active=\(active) configTinted=\(currentIsTinted())")
        return appliedAny
    }
}
