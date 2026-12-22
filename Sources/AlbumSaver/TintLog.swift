import Foundation

/// 轻量文件日志: 记录锁屏/解锁、壁纸设置、菜单栏刷新等关键步骤, 方便排查“解锁后菜单栏变黄”这类只在真实锁屏后出现的问题。
/// 写入 ~/Library/Application Support/AlbumSaver/logs/tint.log, 超过 512KB 自动轮转到 tint.old.log。
@MainActor
enum TintLog {
    private static let maxSize = 512 * 1024
    private static let url = Dirs.make(.applicationSupportDirectory, "logs").appendingPathComponent("tint.log")
    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static var path: String { url.path }

    static func write(_ message: String) {
        let line = "\(timeFmt.string(from: Date())) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.intValue, size > maxSize {
            let old = url.deletingLastPathComponent().appendingPathComponent("tint.old.log")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}
