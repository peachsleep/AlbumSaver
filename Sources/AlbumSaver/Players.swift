import Foundation
import AppKit
import MediaRemoteBridge

struct TrackInfo: Equatable, Sendable {
    var name: String, artist: String, album: String, duration: Double
    var key: String { "\(name)|\(artist)|\(album)" }
    var albumKey: String { "\(artist)|\(album)" }
}

enum MusicPlatform: String, CaseIterable, Identifiable, Sendable {
    case appleMusic, qqMusic, netease, spotify

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .appleMusic: return "Apple Music"
        case .qqMusic: return "QQ音乐"
        case .netease: return "网易云音乐"
        case .spotify: return "Spotify"
        }
    }

    var bundleID: String {
        switch self {
        case .appleMusic: return "com.apple.Music"
        case .qqMusic: return "com.tencent.QQMusicMac"
        case .netease: return "com.netease.163music"
        case .spotify: return "com.spotify.client"
        }
    }

    var isScriptable: Bool { self == .appleMusic || self == .spotify }
}

/// 平台优先级顺序: 越靠前优先级越高。保存到 UserDefaults, 设置页可拖动排序。
final class PlatformSettings: ObservableObject {
    static let shared = PlatformSettings()
    static let defaultsKey = "platformOrderV1"

    @Published var order: [MusicPlatform] {
        didSet { save() }
    }

    private init() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.defaultsKey) ?? []
        var list = saved.compactMap { MusicPlatform(rawValue: $0) }
        for p in MusicPlatform.allCases where !list.contains(p) { list.append(p) }
        order = list
    }

    private func save() {
        UserDefaults.standard.set(order.map(\.rawValue), forKey: Self.defaultsKey)
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var next = order
        next.move(fromOffsets: source, toOffset: destination)
        guard next != order else { return }
        order = next
    }

    func shift(_ platform: MusicPlatform, by delta: Int) {
        guard let i = order.firstIndex(of: platform) else { return }
        let j = i + delta
        guard order.indices.contains(j) else { return }
        var next = order
        next.swapAt(i, j)
        order = next
    }
}

struct PlatformSnapshot {
    var running: Bool = false
    var playing: Bool = false
    var track: TrackInfo?
    var position: Double = 0
    var capturedAt: Date = Date()
    var artworkData: Data?
    var artworkURL: URL?
    var volume: Double?
    var uniqueID: String?

    static let notRunning = PlatformSnapshot()
}

/// 串行执行 AppleScript。NSAppleScript 不是线程安全的, 之前轮询/控制/取封面在多个后台线程同时执行可能互相干扰或失效;
/// 统一排到同一个串行队列, 执行完才回调, 这样调用方的"进行中"标志不会因为卡住而永远不清。
final class AppleScriptRunner: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.albumsaver.applescript", qos: .userInitiated)

    private static func execute(_ source: String) -> NSAppleEventDescriptor? {
        var err: NSDictionary?
        let r = NSAppleScript(source: source)?.executeAndReturnError(&err)
        if let err { NSLog("AS AppleScript error: \(err)") }
        return r
    }

    func run(_ source: String, completion: @escaping @Sendable (NSAppleEventDescriptor?) -> Void) {
        queue.async {
            completion(Self.execute(source))
        }
    }
}

/// 一次轮询的各平台结果; 在并发回调里写入, 加锁保护
final class PollCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [MusicPlatform: PlatformSnapshot] = [:]
    private var volume: Double?

    func set(_ snapshot: PlatformSnapshot, for platform: MusicPlatform) {
        lock.lock(); results[platform] = snapshot; lock.unlock()
    }

    func setVolume(_ v: Double?) {
        guard let v else { return }
        lock.lock(); volume = v; lock.unlock()
    }

    func take() -> (results: [MusicPlatform: PlatformSnapshot], volume: Double?) {
        lock.lock(); defer { lock.unlock() }
        return (results, volume)
    }
}

enum PlayerScripts {
    static let volumeOnly = "output volume of (get volume settings)"

    static let appleMusicInfo = """
    if application "Music" is not running then return {"off"}
    set sysVol to output volume of (get volume settings)
    tell application "Music"
      set pstate to player state as text
      if pstate is "stopped" then return {"stopped", "", "", "", 0, 0, sysVol}
      try
        set t to current track
        return {pstate, name of t, artist of t, album of t, duration of t, player position, sysVol}
      on error
        return {"stopped", "", "", "", 0, 0, sysVol}
      end try
    end tell
    """

    static let spotifyInfo = """
    if application "Spotify" is not running then return {"off"}
    set sysVol to output volume of (get volume settings)
    tell application "Spotify"
      set pstate to player state as text
      if pstate is "stopped" then return {"stopped", "", "", "", 0, 0, sysVol, ""}
      try
        set t to current track
        set d to duration of t
        if d > 10000 then set d to d / 1000
        set artURL to ""
        try
          set artURL to artwork url of t
        end try
        return {pstate, name of t, artist of t, album of t, d, player position, sysVol, artURL}
      on error
        return {"stopped", "", "", "", 0, 0, sysVol, ""}
      end try
    end tell
    """

    static func infoScript(for platform: MusicPlatform) -> String {
        platform == .appleMusic ? appleMusicInfo : spotifyInfo
    }

    private static func number(_ d: NSAppleEventDescriptor?) -> Double {
        guard let d else { return 0 }
        let v = d.doubleValue
        if v != 0 { return v }
        return Double(d.int32Value)
    }

    static func parse(platform: MusicPlatform, _ d: NSAppleEventDescriptor?) -> PlatformSnapshot {
        guard let d, let first = d.atIndex(1)?.stringValue, first != "off" else {
            return .notRunning
        }
        var snap = PlatformSnapshot(running: true, capturedAt: Date())
        if d.numberOfItems >= 7 {
            snap.volume = number(d.atIndex(7))
        }
        guard first == "playing" || first == "paused", d.numberOfItems >= 6 else {
            return snap
        }
        let name = d.atIndex(2)?.stringValue ?? ""
        let artist = d.atIndex(3)?.stringValue ?? ""
        let album = d.atIndex(4)?.stringValue ?? ""
        let duration = max(0, number(d.atIndex(5)))
        let position = max(0, number(d.atIndex(6)))
        snap.playing = first == "playing"
        if !name.isEmpty {
            snap.track = TrackInfo(name: name, artist: artist, album: album, duration: duration)
            snap.position = position
        } else {
            snap.playing = false
        }
        if platform == .spotify, d.numberOfItems >= 8,
           let s = d.atIndex(8)?.stringValue, !s.isEmpty, let url = URL(string: s) {
            snap.artworkURL = url
        }
        return snap
    }
}

enum MediaRemoteAdapter {
    /// 在后台队列调用: 通过系统 perl helper 读取 MediaRemote 指定平台的正在播放信息;
    /// helper 不可用时退回进程内直接查询(仅旧版 macOS 有效)。
    static func probe(_ platform: MusicPlatform) -> PlatformSnapshot {
        var snap = PlatformSnapshot(running: true, capturedAt: Date())
        if let r = MediaRemoteHelper.shared.query(bundleID: platform.bundleID, includeArtwork: false),
           r.hasInfo {
            return apply(r, platform: platform) ?? snap
        }
        guard ASMediaRemote.isAvailable,
              let r = ASMediaRemote.query(bundleID: platform.bundleID, timeout: 0.9, includeArtwork: false),
              r.hasInfo,
              let rawTitle = r.title else { return snap }
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return snap }
        snap.track = TrackInfo(name: title,
                               artist: (r.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                               album: (r.album ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                               duration: max(0, r.duration))
        snap.playing = r.playing
        snap.position = max(0, r.elapsedTime)
        snap.uniqueID = r.trackIdentifier
        snap.capturedAt = Date()
        return snap
    }

    private static func apply(_ r: RemoteNowPlaying, platform: MusicPlatform) -> PlatformSnapshot? {
        guard r.hasInfo, !r.title.isEmpty else { return nil }
        var snap = PlatformSnapshot(running: true, capturedAt: Date())
        snap.track = TrackInfo(name: r.title, artist: r.artist, album: r.album, duration: r.duration)
        snap.playing = r.playing
        snap.position = r.elapsedTime
        snap.uniqueID = r.trackIdentifier
        return snap
    }
}
