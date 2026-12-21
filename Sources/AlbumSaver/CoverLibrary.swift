import Foundation
import AppKit
import ImageIO

struct Cover: Identifiable, Equatable {
    let id: String
    let image: NSImage
    let source: WallSource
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
    /// Apple 榜单列表的本地缓存(24 小时有效, 避免每次启动都请求)
    static let chartList = make(.cachesDirectory, "charts").appendingPathComponent("list.json")
    /// QQ音乐 / 网易云榜单列表缓存
    static let qqChartList = make(.cachesDirectory, "charts").appendingPathComponent("qq.json")
    static let neChartList = make(.cachesDirectory, "charts").appendingPathComponent("netease.json")
    static func fileName(_ key: String) -> String {
        Data(key.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_").prefix(100) + ".jpg"
    }
    static func coverFile(_ id: String) -> URL {
        covers.appendingPathComponent(fileName(id))
    }
}

enum ImageTools {
    /// 按原比例缩小到最长边不超过 maxSide, 输出 JPEG(不裁切、不放大, 保留完整封面构图)
    static func resizedJPEG(_ img: NSImage, maxSide: Int = 1000) -> Data? {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return nil }
        let k = min(1, CGFloat(maxSide) / CGFloat(max(w, h)))
        let tw = max(1, Int((CGFloat(w) * k).rounded()))
        let th = max(1, Int((CGFloat(h) * k).rounded()))
        guard let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: tw, height: th))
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

private struct ChartItem: Codable {
    let id: String
    let art: String
}

private struct ChartListEntry: Codable {
    let fetchedAt: Double
    let items: [ChartItem]
}

actor CoverLibrary {
    static let chartTTL: TimeInterval = 24 * 3600

    // MARK: - 快速展示(磁盘缓存)

    /// 分类磁盘缓存文件属于哪个封面来源(文件名是封面 id 的 base64)
    private nonisolated static func decodeCacheKeyPrefix(_ name: String) -> String {
        var s = name.replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        guard let data = Data(base64Encoded: s) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private nonisolated static func source(forCacheKey key: String) -> WallSource {
        if key.hasPrefix("qq:") { return .qqMusic }
        if key.hasPrefix("ne:") { return .neteaseMusic }
        if key.hasPrefix("chart:") { return .charts }
        if key.hasPrefix("up:") { return .uploads }
        // 旧缓存里 Apple Music 封面 key 为 "歌手|专辑"
        return .appleRecent
    }

    /// 立即显示用: 按当前来源顺序读取已缓存的缩略图; 不联网、不调用 AppleScript
    func loadQuick(limit: Int = 96, order: [WallSource]) async -> [Cover] {
        let orderIndex = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        struct Entry {
            let url: URL
            let id: String
            let source: WallSource
            let date: Date
        }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        var entries: [Entry] = []

        let uploadFiles = (try? FileManager.default.contentsOfDirectory(at: Dirs.uploads, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
        for f in uploadFiles where f.pathExtension == "jpg" {
            let d = (try? f.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
            entries.append(Entry(url: f, id: "up:" + f.lastPathComponent, source: .uploads, date: d))
        }
        let cacheFiles = (try? FileManager.default.contentsOfDirectory(at: Dirs.covers, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
        for f in cacheFiles where f.pathExtension == "jpg" {
            let name = f.deletingPathExtension().lastPathComponent
            let prefix = Self.decodeCacheKeyPrefix(name)
            let src = Self.source(forCacheKey: prefix)
            let d = (try? f.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
            entries.append(Entry(url: f, id: "cache:" + f.lastPathComponent, source: src, date: d))
        }
        entries.sort { a, b in
            let ia = orderIndex[a.source] ?? 99
            let ib = orderIndex[b.source] ?? 99
            if ia != ib { return ia < ib }
            return a.date > b.date
        }

        var out: [Cover] = []
        var seen = Set<String>()
        for e in entries {
            if Task.isCancelled || out.count >= limit { break }
            guard seen.insert(e.id).inserted else { continue }
            if let img = ImageTools.thumbnail(url: e.url, maxPixelSize: 240) {
                out.append(Cover(id: e.id, image: img, source: e.source))
            }
        }
        return out
    }

    // MARK: - 完整加载

    /// 按来源顺序收集封面并去重; 总数不足 minCount 时用榜单补齐, 最多 maxCount 张。
    /// 每个来源有基础配额，避免 Apple 资料库过大时把 QQ音乐/网易云挤掉；当前播放平台来源(boosted)配额更高。
    func load(minCount: Int = 36, maxCount: Int = 120, order: [WallSource], boosted: Set<WallSource> = []) async -> [Cover] {
        var out: [Cover] = []
        var seen = Set<String>()
        func add(_ cs: [Cover]) {
            for c in cs where out.count < maxCount && seen.insert(c.id).inserted { out.append(c) }
        }
        func quota(_ source: WallSource) -> Int {
            let base: Int
            switch source {
            case .uploads: base = 60
            case .appleRecent: base = 20
            case .appleLibrary: base = 28
            case .qqMusic: base = 32
            case .neteaseMusic: base = 32
            case .charts: base = 24
            }
            return boosted.contains(source) ? max(base, 48) : base
        }
        for source in order {
            if Task.isCancelled { return out }
            let remaining = maxCount - out.count
            guard remaining > 0 else { break }
            let limit = min(remaining, quota(source))
            switch source {
            case .uploads:
                add(await uploads())
            case .appleRecent:
                add(await fromMusic(recent: true, limit: limit))
            case .appleLibrary:
                add(await fromMusic(recent: false, limit: limit))
            case .qqMusic:
                add(await qqMusic(limit: limit))
            case .neteaseMusic:
                add(await neteaseMusic(limit: limit))
            case .charts:
                add(await charts(limit: limit))
            }
        }
        if out.count < minCount, !Task.isCancelled {
            add(await charts(limit: minCount - out.count))
        }
        return out
    }

    func uploads() async -> [Cover] {
        let fs = (try? FileManager.default.contentsOfDirectory(at: Dirs.uploads, includingPropertiesForKeys: nil)) ?? []
        return fs.filter { $0.pathExtension == "jpg" }.compactMap { u in
            ImageTools.thumbnail(url: u, maxPixelSize: 240).map { Cover(id: "up:" + u.lastPathComponent, image: $0, source: .uploads) }
        }
    }

    // MARK: - Apple Music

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
        guard let d = osa(listScript), d.numberOfItems > 0 else {
            // Music 没运行/没数据时, 用之前已缓存的 Apple 封面兜底, 避免切换平台刷新后 Apple 封面整批消失
            return cachedAppleCovers(limit: limit, source: recent ? .appleRecent : .appleLibrary)
        }
        var albums: [(key: String, dbid: String)] = []
        var seen = Set<String>()
        for i in 1...d.numberOfItems {
            guard let s = d.atIndex(i)?.stringValue else { continue }
            let p = s.components(separatedBy: "\u{1F}")
            guard p.count == 3, !p[0].isEmpty else { continue }
            let key = p[1] + "|" + p[0]
            if seen.insert(key).inserted { albums.append((key, p[2])) }
        }
        let src: WallSource = recent ? .appleRecent : .appleLibrary
        var covers: [Cover] = []
        var got = Set<String>()
        for a in albums.prefix(recent ? 60 : 150) {
            if Task.isCancelled || covers.count >= limit { break }
            if got.contains(a.key) { continue }
            let f = Dirs.coverFile(a.key)
            if let img = ImageTools.thumbnail(url: f, maxPixelSize: 240) {
                got.insert(a.key); covers.append(Cover(id: a.key, image: img, source: src)); continue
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
            if let r = osa(art), !r.data.isEmpty, let img = NSImage(data: r.data), let jpg = ImageTools.resizedJPEG(img, maxSide: 600) {
                try? jpg.write(to: f)
                if let sq = ImageTools.thumbnail(data: jpg, maxPixelSize: 240) {
                    got.insert(a.key); covers.append(Cover(id: a.key, image: sq, source: src))
                }
            }
        }
        return covers
    }

    /// 扫描磁盘缓存里旧的 Apple Music 封面(key 不含来源前缀)
    private func cachedAppleCovers(limit: Int, source: WallSource) -> [Cover] {
        guard limit > 0 else { return [] }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: Dirs.covers, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
        let sorted = files.filter { $0.pathExtension == "jpg" }.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: keys).contentModificationDate) ?? .distantPast
            return da > db
        }
        var out: [Cover] = []
        for f in sorted {
            if Task.isCancelled || out.count >= limit { break }
            let name = f.deletingPathExtension().lastPathComponent
            let prefix = Self.decodeCacheKeyPrefix(name)
            // 只取 Apple Music 的封面(无来源前缀的 歌手|专辑 key)
            if prefix.contains(":") { continue }
            if let img = ImageTools.thumbnail(url: f, maxPixelSize: 240) {
                out.append(Cover(id: "cache:" + f.lastPathComponent, image: img, source: source))
            }
        }
        return out
    }

    // MARK: - QQ音乐 / 网易云音乐

    private func qqMusic(limit: Int) async -> [Cover] {
        guard limit > 0 else { return [] }
        let local = await covers(from: QQMusicWall.candidates(), source: .qqMusic, limit: limit)
        if Task.isCancelled { return local }
        var covs = local
        let target = min(limit, 24)
        if covs.count < target {
            let need = target - covs.count
            let chartItems = await qqChartItems()
            var seen = Set(covs.map(\.id))
            var candidates: [WallCoverCandidate] = []
            for c in Self.chartCandidates(chartItems) where seen.insert(c.id).inserted {
                candidates.append(c)
            }
            if !candidates.isEmpty {
                let extra = await covers(from: candidates, source: .qqMusic, limit: need)
                covs += extra
            }
        }
        return covs
    }

    private func neteaseMusic(limit: Int) async -> [Cover] {
        guard limit > 0 else { return [] }
        var allCandidates = NeteaseWall.candidates()
        if Task.isCancelled { return [] }
        // 歌单里本地没有详情的曲目, 用公开歌曲接口补齐封面
        let extraIDs = NeteaseWall.playlistTrackIDs()
        if !extraIDs.isEmpty {
            allCandidates += await NeteaseWall.fetchCandidates(ids: Array(extraIDs.prefix(200)))
        }
        let local = await covers(from: allCandidates, source: .neteaseMusic, limit: limit)
        if Task.isCancelled { return local }
        var covs = local
        let target = min(limit, 24)
        if covs.count < target {
            let need = target - covs.count
            let chartItems = await neteaseChartItems()
            var seen = Set(covs.map(\.id))
            var candidates: [WallCoverCandidate] = []
            for c in Self.chartCandidates(chartItems) where seen.insert(c.id).inserted {
                candidates.append(c)
            }
            if !candidates.isEmpty {
                let extra = await covers(from: candidates, source: .neteaseMusic, limit: need)
                covs += extra
            }
        }
        return covs
    }

    // MARK: - 通用封面下载/缓存

    private func covers(from candidates: [WallCoverCandidate], source: WallSource, limit: Int) async -> [Cover] {
        guard limit > 0 else { return [] }
        var out: [Cover] = []
        var missing: [WallCoverCandidate] = []
        var seen = Set<String>()
        for c in candidates {
            if out.count >= limit { break }
            guard seen.insert(c.id).inserted else { continue }
            let f = Dirs.coverFile(c.id)
            if let img = ImageTools.thumbnail(url: f, maxPixelSize: 240) {
                out.append(Cover(id: c.id, image: img, source: source))
            } else {
                missing.append(c)
            }
        }
        let need = limit - out.count
        if need > 0, !missing.isEmpty, !Task.isCancelled {
            let downloaded = await Self.downloadCovers(Array(missing.prefix(need)), source: source)
            out.append(contentsOf: downloaded)
        }
        return out
    }

    private nonisolated static func downloadCovers(_ items: [WallCoverCandidate], source: WallSource) async -> [Cover] {
        guard !items.isEmpty else { return [] }
        var result: [Cover] = []
        let batchSize = 6
        var index = 0
        while index < items.count && !Task.isCancelled {
            let end = min(index + batchSize, items.count)
            let chunk = Array(items[index..<end])
            index = end
            let got: [(Int, Cover?)] = await withTaskGroup(of: (Int, Cover?).self) { group in
                for (i, c) in chunk.enumerated() {
                    group.addTask { (i, await downloadCover(c, source: source)) }
                }
                var pairs: [(Int, Cover?)] = []
                for await p in group { pairs.append(p) }
                return pairs
            }
            for (_, c) in got.sorted(by: { $0.0 < $1.0 }) {
                if let c { result.append(c) }
            }
        }
        return result
    }

    private nonisolated static func downloadCover(_ c: WallCoverCandidate, source: WallSource) async -> Cover? {
        var req = URLRequest(url: c.url, timeoutInterval: 10)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36", forHTTPHeaderField: "User-Agent")
        let host = c.url.host ?? ""
        if host.contains("qq.com") || host.contains("gtimg.cn") {
            req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        } else if host.contains("126.net") || host.contains("163.com") {
            req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        }
        guard let (d, resp) = try? await URLSession.shared.data(for: req),
              !Task.isCancelled,
              ((resp as? HTTPURLResponse)?.statusCode ?? 500) < 400,
              let img = NSImage(data: d),
              let jpg = ImageTools.resizedJPEG(img, maxSide: 600),
              let sq = ImageTools.thumbnail(data: jpg, maxPixelSize: 240) else { return nil }
        try? jpg.write(to: Dirs.coverFile(c.id), options: .atomic)
        return Cover(id: c.id, image: sq, source: source)
    }

    // MARK: - 榜单(不足时补足)

    /// 合并 Apple / QQ音乐 / 网易云榜单，交错排列，保证各家都有机会出现
    func charts(limit: Int = 36) async -> [Cover] {
        guard limit > 0 else { return [] }
        async let cn = chartItems(region: "cn")
        async let us = chartItems(region: "us")
        async let qq = qqChartItems()
        async let ne = neteaseChartItems()
        let lists = await [cn, us, qq, ne]

        var merged: [ChartItem] = []
        var seen = Set<String>()
        var i = 0
        while merged.count < max(limit * 2, 24) {
            var added = false
            for list in lists where i < list.count {
                let it = list[i]
                let cid = Self.coverID(for: it)
                if seen.insert(cid).inserted { merged.append(it) }
                added = true
            }
            if !added { break }
            i += 1
        }
        return await covers(from: Self.chartCandidates(merged), source: .charts, limit: limit)
    }

    private nonisolated static func coverID(for item: ChartItem) -> String {
        if item.id.hasPrefix("qq:") || item.id.hasPrefix("ne:") { return item.id }
        return "chart:" + item.id
    }

    private nonisolated static func chartCandidates(_ items: [ChartItem]) -> [WallCoverCandidate] {
        items.compactMap { it in
            guard let u = URL(string: it.art) else { return nil }
            return WallCoverCandidate(id: coverID(for: it), url: u)
        }
    }

    // Apple 榜单

    private func chartItems(region: String) async -> [ChartItem] {
        let cache = loadChartCache()
        if let e = cache[region], !e.items.isEmpty,
           Date().timeIntervalSince1970 - e.fetchedAt < Self.chartTTL {
            return e.items
        }
        var items: [ChartItem] = []
        if let url = URL(string: "https://rss.marketingtools.apple.com/api/v2/\(region)/music/most-played/50/albums.json") {
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.setValue("AlbumSaver/0.1 (personal use)", forHTTPHeaderField: "User-Agent")
            if let (data, _) = try? await URLSession.shared.data(for: req),
               let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let res = (j["feed"] as? [String: Any])?["results"] as? [[String: Any]] {
                for r in res {
                    guard let id = r["id"] as? String, var art = r["artworkUrl100"] as? String else { continue }
                    art = art.replacingOccurrences(of: "100x100bb", with: "600x600bb")
                    items.append(ChartItem(id: id, art: art))
                }
            }
        }
        // 请求失败时退回过期缓存, 不阻塞封面墙
        if items.isEmpty { return cache[region]?.items ?? [] }
        var all = cache
        all[region] = ChartListEntry(fetchedAt: Date().timeIntervalSince1970, items: items)
        if let d = try? JSONEncoder().encode(all) {
            try? d.write(to: Dirs.chartList, options: .atomic)
        }
        return items
    }

    private func loadChartCache() -> [String: ChartListEntry] {
        guard let d = try? Data(contentsOf: Dirs.chartList),
              let m = try? JSONDecoder().decode([String: ChartListEntry].self, from: d) else { return [:] }
        return m
    }

    // QQ音乐榜单(热歌榜 / 飙升榜)

    private func qqChartItems() async -> [ChartItem] {
        if let e = loadEntry(Dirs.qqChartList), !e.items.isEmpty,
           Date().timeIntervalSince1970 - e.fetchedAt < Self.chartTTL {
            return e.items
        }
        var items: [ChartItem] = []
        var seen = Set<String>()
        for topId in [26, 62] {
            let payload: [String: Any] = [
                "comm": ["ct": 24, "cv": 0],
                "topList": ["module": "musicToplist.ToplistInfoServer",
                            "method": "GetDetail",
                            "param": ["topId": topId, "offset": 0, "num": 30]]
            ]
            guard let body = try? JSONSerialization.data(withJSONObject: payload),
                  let json = String(data: body, encoding: .utf8),
                  var comps = URLComponents(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else { continue }
            comps.queryItems = [URLQueryItem(name: "format", value: "json"), URLQueryItem(name: "data", value: json)]
            guard let url = comps.url else { continue }
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36", forHTTPHeaderField: "User-Agent")
            req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
            guard let (d, _) = try? await URLSession.shared.data(for: req),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let top = j["topList"] as? [String: Any],
                  let dataObj = top["data"] as? [String: Any],
                  let infos = dataObj["songInfoList"] as? [[String: Any]] else { continue }
            for info in infos {
                guard let album = info["album"] as? [String: Any],
                      let mid = album["mid"] as? String, !mid.isEmpty else { continue }
                let id = "qq:" + mid
                if seen.insert(id).inserted {
                    items.append(ChartItem(id: id, art: "https://y.qq.com/music/photo_new/T002R500x500M000\(mid).jpg"))
                }
            }
        }
        if items.isEmpty { return loadEntry(Dirs.qqChartList)?.items ?? [] }
        if let d = try? JSONEncoder().encode(ChartListEntry(fetchedAt: Date().timeIntervalSince1970, items: items)) {
            try? d.write(to: Dirs.qqChartList, options: .atomic)
        }
        return items
    }

    // 网易云榜单(热歌榜 / 飙升榜)

    private func neteaseChartItems() async -> [ChartItem] {
        if let e = loadEntry(Dirs.neChartList), !e.items.isEmpty,
           Date().timeIntervalSince1970 - e.fetchedAt < Self.chartTTL {
            return e.items
        }
        var items: [ChartItem] = []
        var seen = Set<String>()
        for pid in [3778678, 19723756] {
            guard let url = URL(string: "https://music.163.com/api/playlist/detail?id=\(pid)") else { continue }
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36", forHTTPHeaderField: "User-Agent")
            req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
            guard let (d, _) = try? await URLSession.shared.data(for: req),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let result = j["result"] as? [String: Any],
                  let tracks = result["tracks"] as? [[String: Any]] else { continue }
            for t in tracks {
                guard let album = t["album"] as? [String: Any],
                      let raw = album["picUrl"] as? String, !raw.isEmpty else { continue }
                let aid: String
                if let s = album["id"] as? String { aid = s }
                else if let n = album["id"] as? NSNumber { aid = n.stringValue }
                else { continue }
                guard !aid.isEmpty else { continue }
                let id = "ne:" + aid
                guard seen.insert(id).inserted else { continue }
                var s = raw.replacingOccurrences(of: "http://", with: "https://")
                if let q = s.firstIndex(of: "?") { s = String(s[..<q]) }
                items.append(ChartItem(id: id, art: s + "?param=600y600"))
            }
        }
        if items.isEmpty { return loadEntry(Dirs.neChartList)?.items ?? [] }
        if let d = try? JSONEncoder().encode(ChartListEntry(fetchedAt: Date().timeIntervalSince1970, items: items)) {
            try? d.write(to: Dirs.neChartList, options: .atomic)
        }
        return items
    }

    private func loadEntry(_ url: URL) -> ChartListEntry? {
        guard let d = try? Data(contentsOf: url),
              let e = try? JSONDecoder().decode(ChartListEntry.self, from: d) else { return nil }
        return e
    }

    // MARK: - 导入

    /// 导入图片: 保留原比例缩小到最长边 1000 保存; 返回成功数量与每个失败文件的原因
    func importImages(_ urls: [URL]) -> ImportResult {
        var n = 0
        var failures: [ImportFailure] = []
        let supported: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "webp", "bmp", "gif"]
        let fm = FileManager.default
        for u in urls {
            let displayName = u.lastPathComponent.isEmpty ? u.path : u.lastPathComponent
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else {
                failures.append(ImportFailure(name: displayName, reason: "文件不存在或无法访问"))
                continue
            }
            if isDir.boolValue {
                failures.append(ImportFailure(name: displayName, reason: "这是一个文件夹，不是图片文件"))
                continue
            }
            let ext = u.pathExtension.lowercased()
            guard supported.contains(ext) else {
                failures.append(ImportFailure(name: displayName, reason: "不是支持的图片格式（支持 JPG、PNG、HEIC、TIFF、WebP 等）"))
                continue
            }
            // 用 ImageIO 校验并读取
            guard let src = CGImageSourceCreateWithURL(u as CFURL, nil),
                  CGImageSourceGetCount(src) > 0 else {
                failures.append(ImportFailure(name: displayName, reason: "无法读取，可能图片已损坏或格式不受支持"))
                continue
            }
            guard let img = NSImage(contentsOf: u), let jpg = ImageTools.resizedJPEG(img) else {
                failures.append(ImportFailure(name: displayName, reason: "图片尺寸异常，无法处理"))
                continue
            }
            let dest = Dirs.uploads.appendingPathComponent("\(UUID().uuidString).jpg")
            do {
                try jpg.write(to: dest, options: .atomic)
                n += 1
            } catch {
                failures.append(ImportFailure(name: displayName, reason: "写入失败：\(error.localizedDescription)"))
            }
        }
        return ImportResult(imported: n, failures: failures)
    }
}

struct ImportFailure: Sendable {
    let name: String
    let reason: String
}

struct ImportResult: Sendable {
    let imported: Int
    let failures: [ImportFailure]
}
