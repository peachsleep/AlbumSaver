import Foundation
import AppKit

/// 网易云通过 MediaRemote 提供的封面只有 100x100(糊到看不清), 这里用网易云公开搜索接口按
/// 歌名+歌手+专辑+时长匹配到同一首歌, 再下载高清专辑封面(?param=1000y1000)。
/// 匹配不到或网络失败时返回 nil, 调用方会退回 MediaRemote 的低清封面。
enum NeteaseArtwork {
    private static func norm(_ s: String) -> String {
        let lower = s.lowercased()
        return String(lower.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func stripBrackets(_ s: String) -> String {
        var out = ""
        var depth = 0
        for ch in s {
            if "（(【[".contains(ch) { depth += 1; continue }
            if "）)】]".contains(ch) { if depth > 0 { depth -= 1 }; continue }
            if depth == 0 { out.append(ch) }
        }
        return out
    }

    private static func score(song: [String: Any], track: TrackInfo) -> Int {
        let rawName = (song["name"] as? String) ?? ""
        let name = norm(rawName)
        let cleanName = norm(stripBrackets(rawName))
        let nt = norm(track.name)
        let ntc = norm(stripBrackets(track.name))
        let ar = ((song["ar"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
        let artists = norm(ar.joined(separator: " "))
        let al = (song["al"] as? [String: Any]) ?? [:]
        let album = norm((al["name"] as? String) ?? "")
        let na = norm(track.artist)
        let nal = norm(track.album)
        let dt = ((song["dt"] as? Double) ?? 0) / 1000

        var score = 0
        if name == nt || cleanName == ntc { score += 10 }
        else if !nt.isEmpty, name.contains(nt) || nt.contains(name) || (!ntc.isEmpty && (cleanName.contains(ntc) || ntc.contains(cleanName))) { score += 5 }
        if !na.isEmpty {
            let firstArtist = norm(ar.first ?? "")
            if artists.contains(na) || (na.count >= 2 && artists.contains(String(na.prefix(2)))) {
                score += 5
            } else if !firstArtist.isEmpty, na.contains(firstArtist) || firstArtist.contains(na) {
                score += 3
            }
        }
        if !nal.isEmpty {
            if album == nal { score += 4 }
            else if album.contains(nal) || nal.contains(album) { score += 2 }
        }
        if track.duration > 1, dt > 1 {
            let diff = abs(dt - track.duration)
            if diff <= 2 { score += 4 } else if diff <= 5 { score += 2 }
        }
        return score
    }

    private static func hdURL(_ raw: String) -> URL? {
        guard !raw.isEmpty else { return nil }
        var s = raw.replacingOccurrences(of: "http://", with: "https://")
        if let q = s.firstIndex(of: "?") { s = String(s[..<q]) }
        return URL(string: s + "?param=1000y1000")
    }

    static func highRes(track: TrackInfo) async -> NSImage? {
        let q = [track.name, track.artist].filter { !$0.isEmpty }.joined(separator: " ")
        guard !q.isEmpty,
              var comps = URLComponents(string: "https://music.163.com/api/cloudsearch/pc") else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "s", value: q),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "10"),
            URLQueryItem(name: "offset", value: "0")
        ]
        guard let url = comps.url else { return nil }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 8
        cfg.httpMaximumConnectionsPerHost = 2
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        func request(_ u: URL) -> URLRequest {
            var r = URLRequest(url: u)
            r.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36", forHTTPHeaderField: "User-Agent")
            r.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
            return r
        }

        guard let (data, resp) = try? await session.data(for: request(url)),
              ((resp as? HTTPURLResponse)?.statusCode ?? 500) < 400,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = obj["result"] as? [String: Any],
              let songs = result["songs"] as? [[String: Any]], !songs.isEmpty else { return nil }

        var best: (score: Int, url: URL)?
        for s in songs {
            let sc = score(song: s, track: track)
            guard sc >= 8 else { continue }
            let al = (s["al"] as? [String: Any]) ?? [:]
            guard let u = hdURL((al["picUrl"] as? String) ?? "") else { continue }
            if best == nil || sc > best!.score { best = (sc, u) }
        }
        guard let target = best?.url,
              let (imgData, imgResp) = try? await session.data(for: request(target)),
              ((imgResp as? HTTPURLResponse)?.statusCode ?? 500) < 400,
              let img = NSImage(data: imgData) else { return nil }
        // 确认拿到的确实是高清图, 避免把缩略图当高清缓存
        if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil), cg.width >= 300 {
            return img
        }
        return nil
    }
}
