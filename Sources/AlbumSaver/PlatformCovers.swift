import Foundation
import AppKit
import SQLite3

struct WallCoverCandidate: Sendable {
    let id: String
    let url: URL
}

/// 只读访问其他音乐 App 的本地 SQLite（不修改、不锁定）
enum WallSQLite {
    static func strings(path: String, sql: String) -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 400)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let p = sqlite3_column_text(stmt, 0) {
                out.append(String(cString: p))
            }
        }
        return out
    }
}

/// QQ音乐本地歌单 / 最近播放 → 专辑封面
enum QQMusicWall {
    private static var dbPath: String {
        NSHomeDirectory() + "/Library/Containers/com.tencent.QQMusicMac/Data/Library/Application Support/QQMusicMac/qqmusic.sqlite"
    }

    private static func coverURL(_ albumMid: String) -> URL? {
        URL(string: "https://y.qq.com/music/photo_new/T002R500x500M000\(albumMid).jpg")
    }

    /// QQ音乐本地库里 K_SONG_RESERVE9 是专辑 mid，可直接拼出封面地址，不需要登录接口
    static func candidates() -> [WallCoverCandidate] {
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }
        // 最近播放优先，其次歌单(我喜欢等)；文件夹内按加入时间从新到旧
        let sql = """
        SELECT sg.K_SONG_RESERVE9
        FROM NEWFOLDERSONGS s
        JOIN NEWFOLDERS f ON f.seq = s.seq
        JOIN SONGS sg ON sg.id = s.id AND sg.type = s.type
        WHERE f.foldercount > 0 AND length(sg.K_SONG_RESERVE9) > 10
        ORDER BY CASE WHEN f.folderName LIKE '%最近播放%' THEN 0 ELSE 1 END, s.addtime DESC
        LIMIT 600
        """
        let rows = WallSQLite.strings(path: dbPath, sql: sql)
        var seen = Set<String>()
        var out: [WallCoverCandidate] = []
        for raw in rows {
            let mid = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard mid.count > 10, seen.insert(mid).inserted, let u = coverURL(mid) else { continue }
            out.append(WallCoverCandidate(id: "qq:" + mid, url: u))
        }
        return out
    }
}

/// 网易云音乐本地最近播放 / 歌单曲目 → 专辑封面
enum NeteaseWall {
    private static var dbPath: String {
        NSHomeDirectory() + "/Library/Containers/com.netease.163music/Data/Documents/storage/sqlite_storage.sqlite3"
    }

    private static func coverURL(_ raw: String) -> URL? {
        guard !raw.isEmpty else { return nil }
        var s = raw.replacingOccurrences(of: "http://", with: "https://")
        if let q = s.firstIndex(of: "?") { s = String(s[..<q]) }
        return URL(string: s + "?param=600y600")
    }

    static func candidates() -> [WallCoverCandidate] {
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }
        var jsons = WallSQLite.strings(path: dbPath,
                                        sql: "SELECT jsonStr FROM historyTracks ORDER BY playtime DESC LIMIT 300")
        // dbTrack 保存歌单/每日推荐等曲目详情，含专辑封面
        jsons += WallSQLite.strings(path: dbPath,
                                     sql: "SELECT jsonStr FROM dbTrack ORDER BY rowid ASC LIMIT 500")
        var seen = Set<String>()
        var out: [WallCoverCandidate] = []
        for js in jsons {
            guard let data = js.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let album = obj["album"] as? [String: Any] else { continue }
            let aid: String
            if let s = album["id"] as? String { aid = s }
            else if let n = album["id"] as? NSNumber { aid = n.stringValue }
            else { continue }
            guard !aid.isEmpty, let raw = album["picUrl"] as? String, let u = coverURL(raw) else { continue }
            let id = "ne:" + aid
            guard seen.insert(id).inserted else { continue }
            out.append(WallCoverCandidate(id: id, url: u))
        }
        return out
    }

    /// 歌单(playlistTrackIds)里存在、但本地曲目详情表 dbTrack/historyTracks 里没有的歌曲 id
    static func playlistTrackIDs() -> [String] {
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }
        let rows = WallSQLite.strings(path: dbPath, sql: "SELECT jsonStr FROM playlistTrackIds LIMIT 80")
        guard !rows.isEmpty else { return [] }
        let known = Set(
            WallSQLite.strings(path: dbPath, sql: "SELECT id FROM dbTrack") +
            WallSQLite.strings(path: dbPath, sql: "SELECT id FROM historyTracks")
        )
        var seen = Set<String>()
        var out: [String] = []
        for js in rows {
            guard let data = js.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ids = obj["trackIds"] as? [[String: Any]] else { continue }
            for t in ids {
                let tid: String
                if let s = t["id"] as? String { tid = s }
                else if let n = t["id"] as? NSNumber { tid = n.stringValue }
                else { continue }
                guard !tid.isEmpty, !known.contains(tid), seen.insert(tid).inserted else { continue }
                out.append(tid)
            }
        }
        return out
    }

    /// 通过网易云公开歌曲详情接口补齐歌单里缺失的曲目封面（不需要登录）
    static func fetchCandidates(ids: [String]) async -> [WallCoverCandidate] {
        guard !ids.isEmpty else { return [] }
        var out: [WallCoverCandidate] = []
        var seen = Set<String>()
        let batchSize = 100
        var index = 0
        while index < ids.count,
              out.count < 300 {
            let chunk = Array(ids[index..<min(index + batchSize, ids.count)])
            index += batchSize
            guard let listData = try? JSONSerialization.data(withJSONObject: chunk),
                  let listJSON = String(data: listData, encoding: .utf8),
                  var comps = URLComponents(string: "https://music.163.com/api/song/detail") else { continue }
            comps.queryItems = [URLQueryItem(name: "ids", value: listJSON)]
            guard let url = comps.url else { continue }
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36", forHTTPHeaderField: "User-Agent")
            req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
            guard let (d, _) = try? await URLSession.shared.data(for: req),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let songs = j["songs"] as? [[String: Any]] else { continue }
            for s in songs {
                guard let album = s["album"] as? [String: Any],
                      let raw = album["picUrl"] as? String, let u = coverURL(raw) else { continue }
                let aid: String
                if let v = album["id"] as? String { aid = v }
                else if let n = album["id"] as? NSNumber { aid = n.stringValue }
                else { continue }
                guard !aid.isEmpty else { continue }
                let id = "ne:" + aid
                guard seen.insert(id).inserted else { continue }
                out.append(WallCoverCandidate(id: id, url: u))
            }
        }
        return out
    }
}
