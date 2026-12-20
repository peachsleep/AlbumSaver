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

actor LyricsService {
    private let cacheDir: URL = {
        let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlbumSaver/lyrics")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    func lyrics(for t: TrackInfo) async -> [LyricLine] {
        let stable = cacheDir.appendingPathComponent(
            Data(("v2|" + t.key).utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_").prefix(120) + ".json")
        if let d = try? Data(contentsOf: stable),
           let arr = try? JSONDecoder().decode([[String?]].self, from: d) {
            return build(arr.map { ($0[0].flatMap(Double.init) ?? 0, $0[1] ?? "", $0[2]) })
        }
        var result: [(Double, String, String?)] = []
        // 含中日韩字符的优先网易云，否则优先 LRCLIB
        let cjk = (t.name + t.artist).unicodeScalars.contains { $0.value > 0x2E80 }
        let order: [(TrackInfo) async -> [(Double, String, String?)]] =
            cjk ? [netease, lrclib] : [lrclib, netease]
        for src in order {
            result = await src(t)
            if !result.isEmpty { break }
        }
        if !result.isEmpty {
            let arr = result.map { [String($0.0), $0.1, $0.2] as [String?] }
            try? JSONEncoder().encode(arr).write(to: stable)
        }
        return build(result)
    }

    private func build(_ r: [(Double, String, String?)]) -> [LyricLine] {
        r.enumerated().map { LyricLine(id: $0.offset, time: $0.element.0, text: $0.element.1, translation: $0.element.2) }
    }

    private func getJSON(_ url: URL, headers: [String: String] = [:]) async -> Any? {
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue("AlbumSaver/0.1 (personal use)", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        guard let (d, _) = try? await URLSession.shared.data(for: req) else { return nil }
        return try? JSONSerialization.jsonObject(with: d)
    }

    // MARK: LRCLIB
    private func lrclib(_ t: TrackInfo) async -> [(Double, String, String?)] {
        var c = URLComponents(string: "https://lrclib.net/api/search")!
        c.queryItems = [.init(name: "track_name", value: t.name), .init(name: "artist_name", value: t.artist)]
        guard let arr = await getJSON(c.url!) as? [[String: Any]] else { return [] }
        let cands = arr.filter {
            ($0["syncedLyrics"] as? String)?.isEmpty == false
                && Self.nameMatches($0["trackName"] as? String ?? "", t.name)
                && Self.artistMatches(t.artist, [$0["artistName"] as? String ?? ""])
        }
        let best = cands.min { abs(($0["duration"] as? Double ?? 0) - t.duration) < abs(($1["duration"] as? Double ?? 0) - t.duration) }
        guard let best, abs((best["duration"] as? Double ?? 0) - t.duration) < 5,
              let lrc = best["syncedLyrics"] as? String else { return [] }
        return LRC.parse(lrc).map { ($0.0, $0.1, nil) }
    }

    // MARK: 匹配辅助
    /// 去掉括号内容、标点、空白和大小写, 用于比较歌名/歌手
    private static func norm(_ s: String) -> String {
        var t = s.lowercased()
        t = t.replacingOccurrences(of: #"[\(\[（【].*?[\)\]）】]"#, with: "", options: .regularExpression)
        t = t.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        return t.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }
    private static func nameMatches(_ a: String, _ b: String) -> Bool {
        let x = norm(a), y = norm(b)
        return !x.isEmpty && x == y
    }
    private static func artistMatches(_ want: String, _ got: [String]) -> Bool {
        let w = norm(want)
        if w.isEmpty { return true }
        return got.contains { let g = norm($0); return !g.isEmpty && (w.contains(g) || g.contains(w)) }
    }

    // MARK: 网易云（非官方接口）
    private func netease(_ t: TrackInfo) async -> [(Double, String, String?)] {
        var c = URLComponents(string: "https://music.163.com/api/search/get")!
        c.queryItems = [.init(name: "s", value: "\(t.name) \(t.artist)"), .init(name: "type", value: "1"), .init(name: "limit", value: "10")]
        let h = ["Referer": "https://music.163.com"]
        guard let j = await getJSON(c.url!, headers: h) as? [String: Any],
              let songs = (j["result"] as? [String: Any])?["songs"] as? [[String: Any]] else { return [] }
        // 候选必须同时: 歌名一致、歌手一致、时长相差小于 6 秒; 再按时长差排序, 同名多版本依次尝试(跳过没有时间轴的)
        let cands = songs.compactMap { s -> (Int, Double)? in
            guard let id = s["id"] as? Int, let name = s["name"] as? String,
                  Self.nameMatches(name, t.name) else { return nil }
            let artists = (s["artists"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
            guard Self.artistMatches(t.artist, artists) else { return nil }
            let dur = (s["duration"] as? Double ?? 0) / 1000
            let diff = abs(dur - t.duration)
            return diff < 6 ? (id, diff) : nil
        }.sorted { $0.1 < $1.1 }
        for cand in cands.prefix(3) {
            var l = URLComponents(string: "https://music.163.com/api/song/lyric")!
            l.queryItems = [.init(name: "id", value: String(cand.0)), .init(name: "lv", value: "1"), .init(name: "tv", value: "1")]
            guard let lj = await getJSON(l.url!, headers: h) as? [String: Any],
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
