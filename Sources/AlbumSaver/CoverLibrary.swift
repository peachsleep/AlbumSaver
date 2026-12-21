import Foundation
import AppKit
import ImageIO

struct Cover: Identifiable, Equatable {
    let id: String
    let image: NSImage
    let source: Int   // 0 最近播放 1 资料库 2 榜单 3 自己上传
}

/// 封面磁盘缓存: ~/Library/Caches/AlbumSaver/covers/<md5-like>.jpg ; 上传图在 Application Support/AlbumSaver/uploads
enum Dirs {
    static func make(_ base: FileManager.SearchPathDirectory, _ sub: String) -> URL {
        let u = FileManager.default.urls(for: base, in: .userDomainMask)[0].appendingPathComponent("AlbumSaver/" + sub)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static let covers = make(.cachesDirectory, "covers")
    static let uploads = make(.applicationSupportDirectory, "uploads")
    static func fileName(_ key: String) -> String {
        Data(key.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_").prefix(100) + ".jpg"
    }
}

enum ImageTools {
    /// 居中裁成正方形并缩放到 size，输出 JPEG
    static func squareJPEG(_ img: NSImage, size: Int = 1000) -> Data? {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = cg.width, h = cg.height, s = min(w, h)
        guard let crop = cg.cropping(to: CGRect(x: (w - s) / 2, y: (h - s) / 2, width: s, height: s)),
              let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: size, height: size))
        guard let out = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: out).representation(using: .jpeg, properties: [.compressionFactor: 0.88])
    }

    /// 用 ImageIO 直接读缩略图, 避免把磁盘上的 600/1000px 大图整张解码进内存
    private static func thumbnail(_ src: CGImageSource, maxPixelSize: Int) -> NSImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    static func thumbnail(url: URL, maxPixelSize: Int = 240) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(src, maxPixelSize: maxPixelSize)
    }

    static func thumbnail(data: Data, maxPixelSize: Int = 240) -> NSImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(src, maxPixelSize: maxPixelSize)
    }
}

actor CoverLibrary {
    /// 返回按优先级、去重后的封面; 总数不足 minCount 时用榜单补齐, 最多 maxCount 张
    func load(minCount: Int = 36, maxCount: Int = 120) async -> [Cover] {
        var out: [Cover] = []
        var seen = Set<String>()
        func add(_ cs: [Cover]) {
            for c in cs where out.count < maxCount && seen.insert(c.id).inserted { out.append(c) }
        }
        add(await uploads())
        if out.count < maxCount { add(await fromMusic(recent: true, limit: maxCount - out.count)) }
        if out.count < maxCount { add(await fromMusic(recent: false, limit: maxCount - out.count)) }
        if out.count < minCount { add(await charts(limit: minCount - out.count)) }
        return out
    }

    func uploads() async -> [Cover] {
        let fs = (try? FileManager.default.contentsOfDirectory(at: Dirs.uploads, includingPropertiesForKeys: nil)) ?? []
        return fs.filter { $0.pathExtension == "jpg" }.compactMap { u in
            ImageTools.thumbnail(url: u, maxPixelSize: 240).map { Cover(id: "up:" + u.lastPathComponent, image: $0, source: 3) }
        }
    }

    private func osa(_ src: String) -> NSAppleEventDescriptor? {
        var err: NSDictionary?
        let r = NSAppleScript(source: src)?.executeAndReturnError(&err)
        if let err { NSLog("AppleScript error: \(err)") }
        return r
    }

    /// 从 Music 取专辑封面: 每个专辑取一首歌的第一张封面，写入磁盘缓存
    func fromMusic(recent: Bool, limit: Int) async -> [Cover] {
        guard limit > 0 else { return [] }
        let pl = recent ? "playlist \"最近播放\"" : "library playlist 1"
        let listScript = """
        if application "Music" is not running then return {}
        tell application "Music"
          try
            set ts to tracks of \(pl)
            set n to count of ts
            if n > 400 then set ts to items 1 thru 400 of ts
            set out to {}
            repeat with t in ts
              set end of out to (album of t) & "\u{1F}" & (artist of t) & "\u{1F}" & (database ID of t)
            end repeat
            return out
          on error
            return {}
          end try
        end tell
        """
        guard let d = osa(listScript), d.numberOfItems > 0 else { return [] }
        var albums: [(key: String, dbid: String)] = []
        var seen = Set<String>()
        for i in 1...d.numberOfItems {
            guard let s = d.atIndex(i)?.stringValue else { continue }
            let p = s.components(separatedBy: "\u{1F}")
            guard p.count == 3, !p[0].isEmpty else { continue }
            let key = p[1] + "|" + p[0]
            if seen.insert(key).inserted { albums.append((key, p[2])) }
        }
        var covers: [Cover] = []
        var got = Set<String>()
        for a in albums.prefix(recent ? 60 : 150) {
            if covers.count >= limit { break }
            if got.contains(a.key) { continue }
            let f = Dirs.covers.appendingPathComponent(Dirs.fileName(a.key))
            if let img = ImageTools.thumbnail(url: f, maxPixelSize: 240) {
                got.insert(a.key); covers.append(Cover(id: a.key, image: img, source: recent ? 0 : 1)); continue
            }
            let art = """
            tell application "Music"
              try
                return raw data of artwork 1 of (first track whose database ID is \(a.dbid))
              on error
                return ""
              end try
            end tell
            """
            if let r = osa(art), !r.data.isEmpty, let img = NSImage(data: r.data), let jpg = ImageTools.squareJPEG(img, size: 600) {
                try? jpg.write(to: f)
                if let sq = ImageTools.thumbnail(data: jpg, maxPixelSize: 240) {
                    got.insert(a.key); covers.append(Cover(id: a.key, image: sq, source: recent ? 0 : 1))
                }
            }
        }
        return covers
    }

    /// Apple 公开榜单(只取两个地区, 用于本地封面不足时补齐)
    func charts(limit: Int = 36) async -> [Cover] {
        var covers: [Cover] = []
        outer: for region in ["cn", "us"] {
            guard let url = URL(string: "https://rss.marketingtools.apple.com/api/v2/\(region)/music/most-played/50/albums.json"),
                  let (data, _) = try? await URLSession.shared.data(from: url),
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let res = (j["feed"] as? [String: Any])?["results"] as? [[String: Any]] else { continue }
            for r in res.prefix(25) {
                if covers.count >= limit { break outer }
                guard let id = r["id"] as? String, var art = r["artworkUrl100"] as? String else { continue }
                art = art.replacingOccurrences(of: "100x100bb", with: "600x600bb")
                let f = Dirs.covers.appendingPathComponent(Dirs.fileName("chart:" + id))
                if let img = ImageTools.thumbnail(url: f, maxPixelSize: 240) {
                    covers.append(Cover(id: "chart:" + id, image: img, source: 2)); continue
                }
                guard let u = URL(string: art), let (d, _) = try? await URLSession.shared.data(from: u),
                      let img = NSImage(data: d), let jpg = ImageTools.squareJPEG(img, size: 600) else { continue }
                try? jpg.write(to: f)
                if let sq = ImageTools.thumbnail(data: jpg, maxPixelSize: 240) {
                    covers.append(Cover(id: "chart:" + id, image: sq, source: 2))
                }
            }
        }
        return covers
    }

    /// 导入图片: 居中裁成正方形，缩放到 1000x1000 保存
    func importImages(_ urls: [URL]) -> Int {
        var n = 0
        for u in urls {
            guard let img = NSImage(contentsOf: u), let jpg = ImageTools.squareJPEG(img) else { continue }
            let name = "\(UUID().uuidString).jpg"
            if (try? jpg.write(to: Dirs.uploads.appendingPathComponent(name))) != nil { n += 1 }
        }
        return n
    }
}
