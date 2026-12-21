import Foundation

struct LyricLine: Identifiable, Equatable {
    let id: Int
    let time: Double
    let text: String
    var translation: String?
}

enum LRC {
    static func parse(_ s: String) -> [(Double, String)] {
        var out: [(Double, String)] = []
        let re = try! NSRegularExpression(pattern: #"\[(\d+):(\d+(?:\.\d+)?)\]"#)
        for raw in s.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            let ns = line as NSString
            let ms = re.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard let last = ms.last else { continue }
            let text = ns.substring(from: last.range.upperBound).trimmingCharacters(in: .whitespaces)
            for m in ms {
                let mm = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let ss = Double(ns.substring(with: m.range(at: 2))) ?? 0
                out.append((mm * 60 + ss, text))
            }
        }
        return out.sorted { $0.0 < $1.0 }
    }
}

/// 歌词相关设置; `allowUnofficialLyrics` 默认关闭
enum LyricsSettings {
    static let allowUnofficialKey = "allowUnofficialLyrics"
}

/// 歌词来源统一接口: 输入歌曲信息, 返回 (时间轴秒, 原文, 翻译)
protocol LyricsSource: Sendable {
    var name: String { get }
    func fetch(_ t: TrackInfo) async -> [(Double, String, String?)]
}

enum LyricsHTTP {
    static func getJSON(_ url: URL, headers: [String: String] = [:], timeout: TimeInterval = 12) async -> Any? {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("AlbumSaver/0.1 (personal use)", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        guard let (d, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) { return nil }
        return try? JSONSerialization.jsonObject(with: d)
    }
}

enum LyricsMatch {
    /// 去掉括号内容、标点、空白和大小写, 用于比较歌名/歌手
    static func norm(_ s: String) -> String {
        var t = s.lowercased()
        t = t.replacingOccurrences(of: #"[\(\[（【].*?[\)\]）】]"#, with: "", options: .regularExpression)
        t = t.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        return t.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }
    static func nameMatches(_ a: String, _ b: String) -> Bool {
        let x = norm(a), y = norm(b)
        return !x.isEmpty && x == y
    }
    static func artistMatches(_ want: String, _ got: [String]) -> Bool {
        let w = norm(want)
        if w.isEmpty { return true }
        return got.contains { let g = norm($0); return !g.isEmpty && (w.contains(g) || g.contains(w)) }
    }
    /// 去掉歌名里的版本/合作标注, 作为接口查不到精确歌名时的兜底查询
    static func cleanTitle(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"[\(\[（【{].*?[\)\]）】}]"#, with: "", options: .regularExpression)
        if let r = t.range(of: " - ") { t = String(t[..<r.lowerBound]) }
        t = t.replacingOccurrences(of: #"(?i)\s+(feat\.?|ft\.?|featuring)\s+.*$"#, with: "", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespaces)
    }
    /// 多歌手时只取第一位, 用于兜底查询
    static func primaryArtist(_ s: String) -> String {
        let separators = [" & ", ", ", " feat. ", " ft. ", " featuring ", " with ", " / ", "、", " x "]
        var t = s
        for sep in separators {
            if let r = t.range(of: sep, options: .caseInsensitive) { t = String(t[..<r.lowerBound]) }
        }
        return t.trimmingCharacters(in: .whitespaces)
    }
}

/// LRCLIB 公开歌词接口
/// 之前单连接请求在部分网络下经常卡在 TLS/下载阶段导致超时、整首歌没歌词;
/// 现在对每个候选查询并发两条独立短连接, 谁先成功用谁, 失败时再补一轮重试。
struct LRCLIBSource: LyricsSource {
    let name = "LRCLIB"

    struct Candidate {
        let track: String
        let artist: String
        let album: String?
        let duration: Double?
        var key: String {
            "\(track)|\(artist)|\(album ?? "")|\(duration.map { String(Int($0.rounded())) } ?? "")"
        }
        var url: URL? {
            var c = URLComponents(string: "https://lrclib.net/api/get")!
            var items: [URLQueryItem] = [
                .init(name: "track_name", value: track),
                .init(name: "artist_name", value: artist)
            ]
            if let album, !album.isEmpty { items.append(.init(name: "album_name", value: album)) }
            if let duration, duration > 0 { items.append(.init(name: "duration", value: String(Int(duration.rounded())))) }
            c.queryItems = items
            return c.url
        }
    }

    private enum FetchResult {
        case data([String: Any])
        case notFound
        case failed
    }
    private struct JobOutcome {
        let key: String
        let kind: Kind
        enum Kind {
            case lyrics([(Double, String, String?)])
            case definitive   // 服务器明确没有同步歌词 / 404 / 时长不匹配
            case failed       // 网络超时等, 可以重试
        }
    }
    private enum RaceOutcome {
        case lyrics([(Double, String, String?)])
        case done
        case retry([Candidate])
    }

    private func candidates(for t: TrackInfo) -> [Candidate] {
        var out: [Candidate] = []
        func add(_ track: String, _ artist: String, _ album: String?, _ duration: Double?) {
            let n = track.trimmingCharacters(in: .whitespacesAndNewlines)
            let a = artist.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !n.isEmpty, !a.isEmpty else { return }
            let c = Candidate(track: n, artist: a, album: album, duration: duration)
            guard !out.contains(where: { $0.key == c.key }) else { return }
            out.append(c)
        }
        add(t.name, t.artist, t.album.isEmpty ? nil : t.album, t.duration)
        add(t.name, t.artist, nil, nil)
        add(LyricsMatch.cleanTitle(t.name), LyricsMatch.primaryArtist(t.artist), nil, nil)
        return out
    }

    private static func request(_ url: URL, timeout: TimeInterval) async -> FetchResult {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpMaximumConnectionsPerHost = 1
        cfg.waitsForConnectivity = false
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("AlbumSaver/0.1 (personal use)", forHTTPHeaderField: "User-Agent")
        do {
            let (d, resp) = try await session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404 || status == 400 { return .notFound }
            guard (200...299).contains(status),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return .failed }
            return .data(j)
        } catch {
            return .failed
        }
    }

    private static func parse(_ j: [String: Any], track t: TrackInfo) -> [(Double, String, String?)]? {
        guard let lrc = j["syncedLyrics"] as? String, !lrc.isEmpty else { return nil }
        if t.duration > 10, let d = j["duration"] as? Double, d > 0, abs(d - t.duration) > 8 {
            return nil
        }
        let parsed = LRC.parse(lrc)
        guard !parsed.isEmpty else { return nil }
        return parsed.map { ($0.0, $0.1, nil) }
    }

    private func race(_ candidates: [Candidate], track t: TrackInfo) async -> RaceOutcome {
        // 每个候选 2 条独立连接; 候选通常为 2 个(精确 + 通用), 即最多 4 个很小的请求
        var keys = Set<String>()
        var failedKeys = Set<String>()
        var definitiveKeys = Set<String>()
        var found: [(Double, String, String?)]?
        let timeout: TimeInterval = 5.0
        await withTaskGroup(of: JobOutcome.self) { group in
            for c in candidates {
                guard let url = c.url else { continue }
                for _ in 0..<2 {
                    group.addTask {
                        switch await Self.request(url, timeout: timeout) {
                        case .notFound:
                            return JobOutcome(key: c.key, kind: .definitive)
                        case .failed:
                            return JobOutcome(key: c.key, kind: .failed)
                        case .data(let j):
                            if let lyrics = Self.parse(j, track: t) {
                                return JobOutcome(key: c.key, kind: .lyrics(lyrics))
                            }
                            return JobOutcome(key: c.key, kind: .definitive)
                        }
                    }
                }
            }
            for await o in group {
                switch o.kind {
                case .lyrics(let l):
                    if found == nil {
                        found = l
                        group.cancelAll()
                    }
                case .definitive:
                    definitiveKeys.insert(o.key)
                case .failed:
                    failedKeys.insert(o.key)
                }
                if found != nil { break }
            }
            if found != nil { group.cancelAll() }
        }
        if let found { return .lyrics(found) }
        keys = failedKeys.subtracting(definitiveKeys)
        let remaining = candidates.filter { keys.contains($0.key) }
        return remaining.isEmpty ? .done : .retry(remaining)
    }

    func fetch(_ t: TrackInfo) async -> [(Double, String, String?)] {
        var cands = candidates(for: t)
        for round in 0..<3 {
            if Task.isCancelled || cands.isEmpty { return [] }
            if round > 0 {
                // 上一轮可能是网络抖动; 稍等后换新连接重试
                try? await Task.sleep(nanoseconds: 150_000_000)
                if Task.isCancelled { return [] }
            }
            switch await race(cands, track: t) {
            case .lyrics(let l):
                return l
            case .done:
                return []
            case .retry(let remaining):
                cands = remaining
            }
        }
        return []
    }
}

/// 网易云歌词: 非官方接口, 只有在用户主动开启设置后才使用;
/// 只会把歌名和歌手名发给 music.163.com, 不发送账号信息
struct NeteaseSource: LyricsSource {
    let name = "网易云(非官方)"
    func fetch(_ t: TrackInfo) async -> [(Double, String, String?)] {
        var c = URLComponents(string: "https://music.163.com/api/search/get")!
        c.queryItems = [.init(name: "s", value: "\(t.name) \(t.artist)"), .init(name: "type", value: "1"), .init(name: "limit", value: "10")]
        let h = ["Referer": "https://music.163.com"]
        guard let url = c.url, let j = await LyricsHTTP.getJSON(url, headers: h) as? [String: Any],
              let songs = (j["result"] as? [String: Any])?["songs"] as? [[String: Any]] else { return [] }
        // 候选必须同时: 歌名一致、歌手一致、时长相差小于 6 秒; 再按时长差排序, 同名多版本依次尝试(跳过没有时间轴的)
        let cands = songs.compactMap { s -> (Int, Double)? in
            guard let id = s["id"] as? Int, let name = s["name"] as? String,
                  LyricsMatch.nameMatches(name, t.name) else { return nil }
            let artists = (s["artists"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
            guard LyricsMatch.artistMatches(t.artist, artists) else { return nil }
            let dur = (s["duration"] as? Double ?? 0) / 1000
            let diff = abs(dur - t.duration)
            return diff < 6 ? (id, diff) : nil
        }.sorted { $0.1 < $1.1 }
        for cand in cands.prefix(3) {
            if Task.isCancelled { break }
            var l = URLComponents(string: "https://music.163.com/api/song/lyric")!
            l.queryItems = [.init(name: "id", value: String(cand.0)), .init(name: "lv", value: "1"), .init(name: "tv", value: "1")]
            guard let url = l.url, let lj = await LyricsHTTP.getJSON(url, headers: h) as? [String: Any],
                  let lrc = (lj["lrc"] as? [String: Any])?["lyric"] as? String else { continue }
            let main = LRC.parse(lrc)
            guard main.count >= 3 else { continue }
            let tr = ((lj["tlyric"] as? [String: Any])?["lyric"] as? String).map(LRC.parse) ?? []
            let trMap = Dictionary(tr.map { (String(format: "%.2f", $0.0), $0.1) }, uniquingKeysWith: { a, _ in a })
            return main.map { ($0.0, $0.1, trMap[String(format: "%.2f", $0.0)]) }
        }
        return []
    }
}

actor LyricsService {
    private let lrclib = LRCLIBSource()
    private let netease = NeteaseSource()
    private let cacheDir: URL = {
        let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlbumSaver/lyrics")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    func lyrics(for t: TrackInfo) async -> [LyricLine] {
        let allowUnofficial = UserDefaults.standard.bool(forKey: LyricsSettings.allowUnofficialKey)
        // 缓存键包含是否允许非官方源: 关掉开关后不会继续显示之前从网易云缓存的歌词
        let stable = cacheDir.appendingPathComponent(
            Data(("v3|" + (allowUnofficial ? "u" : "l") + "|" + t.key).utf8)
                .base64EncodedString().replacingOccurrences(of: "/", with: "_").prefix(120) + ".json")
        if let d = try? Data(contentsOf: stable),
           let arr = try? JSONDecoder().decode([[String?]].self, from: d) {
            return build(arr.map { ($0[0].flatMap(Double.init) ?? 0, $0[1] ?? "", $0[2]) })
        }
        // 默认只用 LRCLIB; 仅当用户开启开关时才加入网易云
        // 含中日韩字符: 网易云优先、LRCLIB 兜底; 其他: LRCLIB 优先、网易云兜底
        var order: [any LyricsSource] = [lrclib]
        if allowUnofficial {
            let cjk = (t.name + t.artist).unicodeScalars.contains { $0.value > 0x2E80 }
            order = cjk ? ([netease, lrclib] as [any LyricsSource]) : ([lrclib, netease] as [any LyricsSource])
        }
        var result: [(Double, String, String?)] = []
        for src in order {
            if Task.isCancelled { break }
            result = await src.fetch(t)
            if Task.isCancelled { return [] }
            if !result.isEmpty { break }
        }
        if !result.isEmpty {
            let arr = result.map { [String($0.0), $0.1, $0.2] as [String?] }
            try? JSONEncoder().encode(arr).write(to: stable, options: .atomic)
        }
        return build(result)
    }

    private func build(_ r: [(Double, String, String?)]) -> [LyricLine] {
        r.enumerated().map { LyricLine(id: $0.offset, time: $0.element.0, text: $0.element.1, translation: $0.element.2) }
    }
}
