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
/// 用 /api/get 精确获取(单条、响应小、快); 旧的 /api/search 对热门歌会返回几百 KB 的多条结果,
/// 经常超过超时时间导致"有些歌没有歌词", 只作为最后兜底。
struct LRCLIBSource: LyricsSource {
    let name = "LRCLIB"

    private func get(track: String, artist: String, album: String?, duration: Double?) async -> [String: Any]? {
        guard !track.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var c = URLComponents(string: "https://lrclib.net/api/get")!
        var items: [URLQueryItem] = [
            .init(name: "track_name", value: track),
            .init(name: "artist_name", value: artist)
        ]
        if let album, !album.isEmpty { items.append(.init(name: "album_name", value: album)) }
        if let duration, duration > 0 { items.append(.init(name: "duration", value: String(Int(duration.rounded())))) }
        c.queryItems = items
        guard let url = c.url, let j = await LyricsHTTP.getJSON(url, timeout: 15) as? [String: Any] else { return nil }
        return j
    }

    func fetch(_ t: TrackInfo) async -> [(Double, String, String?)] {
        let cleanName = LyricsMatch.cleanTitle(t.name)
        let primary = LyricsMatch.primaryArtist(t.artist)
        let attempts: [(String, String, String?, Double?)] = [
            (t.name, t.artist, t.album, t.duration),
            (t.name, t.artist, nil, t.duration),
            (cleanName, primary, nil, t.duration),
            (cleanName, primary, nil, nil)
        ]
        var seen = Set<String>()
        for a in attempts {
            if Task.isCancelled { break }
            let key = "\(a.0)|\(a.1)|\(a.2 ?? "")|\(a.3.map { String(Int($0.rounded())) } ?? "")"
            if !seen.insert(key).inserted { continue }
            guard let j = await get(track: a.0, artist: a.1, album: a.2, duration: a.3) else { continue }
            guard let lrc = j["syncedLyrics"] as? String, !lrc.isEmpty else { continue }
            let parsed = LRC.parse(lrc)
            if !parsed.isEmpty { return parsed.map { ($0.0, $0.1, nil) } }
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
