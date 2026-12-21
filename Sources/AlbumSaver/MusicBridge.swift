import Foundation
import AppKit

struct TrackInfo: Equatable {
    var name: String, artist: String, album: String, duration: Double
    var key: String { "\(name)|\(artist)|\(album)" }
    var albumKey: String { "\(artist)|\(album)" }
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

@MainActor
final class MusicBridge: ObservableObject {
    @Published var track: TrackInfo?
    @Published var playing = false
    @Published var musicRunning = false
    /// 第一次轮询完成前不要当成"没有播放"去显示封面墙(否则播放中启动也会先触发一次封面加载)
    @Published var ready = false
    @Published var volume: Double = 50
    var adjustingVolume = false
    @Published var artwork: NSImage?
    @Published var artworkKey = ""
    private var fetchingKey = ""
    private var attempts: [String: Int] = [:]
    private(set) var basePosition: Double = 0
    private(set) var baseTime = Date()
    private var timer: Timer?
    private var pollInFlight = false
    private let runner = AppleScriptRunner()

    var position: Double {
        playing ? basePosition + Date().timeIntervalSince(baseTime) : basePosition
    }

    func start() {
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: .init("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private static let infoScript = """
    if application "Music" is not running then return {"off"}
    set sysVol to output volume of (get volume settings)
    tell application "Music"
      set pstate to player state as text
      if pstate is "stopped" then return {pstate}
      try
        set t to current track
        return {pstate, name of t, artist of t, album of t, duration of t, player position, sysVol}
      on error
        return {"stopped"}
      end try
    end tell
    """

    private static let artScript = """
    tell application "Music"
      try
        set t to current track
        return {artist of t, album of t, raw data of artwork 1 of t}
      on error
        return {}
      end try
    end tell
    """

    func command(_ cmd: String) {
        runner.run("if application \"Music\" is running then tell application \"Music\" to \(cmd)") { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }
    func next() { command("next track") }
    func previous() { command("previous track") }
    func togglePlay() {
        basePosition = position; baseTime = Date(); playing.toggle()
        command("playpause")
    }
    func seek(to s: Double) {
        basePosition = s; baseTime = Date()
        command("set player position to \(s)")
    }
    func setVolume(_ v: Double) {
        volume = v
        runner.run("set volume output volume \(Int(v))") { _ in }
    }

    /// 从桌面迷你窗操作: Music 没运行时先启动它再执行; 上一首/下一首会确保开始播放, 之后恢复轮询
    func performFromMini(_ action: MiniPlaybackAction) {
        if action == .playPause, musicRunning {
            togglePlay()
            return
        }
        let src: String
        switch action {
        case .previous:
            src = "tell application \"Music\"\n  try\n    previous track\n  end try\n  play\nend tell"
        case .next:
            src = "tell application \"Music\"\n  try\n    next track\n  end try\n  play\nend tell"
        case .playPause:
            src = "tell application \"Music\"\n  play\nend tell"
        }
        runner.run(src) { [weak self] _ in
            Task { @MainActor in
                self?.poll()
                // Music 刚启动时状态可能还没稳定, 稍后再读一次
                try? await Task.sleep(nanoseconds: 700_000_000)
                self?.poll()
            }
        }
    }

    func poll() {
        guard !pollInFlight else { return }
        pollInFlight = true
        runner.run(Self.infoScript) { [weak self] d in
            Task { @MainActor in
                guard let self else { return }
                self.pollInFlight = false
                self.apply(d)
            }
        }
    }

    private func apply(_ d: NSAppleEventDescriptor?) {
        if !ready { ready = true }
        guard let d, d.numberOfItems >= 1, let pstate = d.atIndex(1)?.stringValue else { return }
        let running = pstate != "off"
        if musicRunning != running { musicRunning = running }
        guard pstate == "playing" || pstate == "paused", d.numberOfItems >= 7 else {
            if playing { playing = false }
            return
        }
        let t = TrackInfo(name: d.atIndex(2)?.stringValue ?? "",
                          artist: d.atIndex(3)?.stringValue ?? "",
                          album: d.atIndex(4)?.stringValue ?? "",
                          duration: d.atIndex(5)?.doubleValue ?? 0)
        basePosition = d.atIndex(6)?.doubleValue ?? 0
        let newVolume = d.atIndex(7)?.doubleValue ?? volume
        // 只有数值真的变化才写 @Published, 避免每秒无意义地让整个画面重新求值
        if !adjustingVolume, abs(newVolume - volume) > 0.01 { volume = newVolume }
        baseTime = Date()
        let newPlaying = (pstate == "playing")
        if playing != newPlaying { playing = newPlaying }
        if t != track { track = t }
        if artworkKey != t.albumKey, fetchingKey != t.albumKey, attempts[t.albumKey, default: 0] < 6 { fetchArtwork(for: t.albumKey) }
    }

    private func fetchArtwork(for key: String) {
        fetchingKey = key
        attempts[key, default: 0] += 1
        runner.run(Self.artScript) { [weak self] d in
            var gotKey = "", img: NSImage?
            if let d, d.numberOfItems >= 3 {
                gotKey = "\(d.atIndex(1)?.stringValue ?? "")|\(d.atIndex(2)?.stringValue ?? "")"
                if let data = d.atIndex(3)?.data, !data.isEmpty { img = NSImage(data: data) }
            }
            Task { @MainActor in
                guard let self else { return }
                if self.fetchingKey == key { self.fetchingKey = "" }
                // 只接受与请求专辑一致的封面; 失败或已切歌则下一次轮询自动重试
                if gotKey == key, let img {
                    self.artwork = img
                    self.artworkKey = key
                }
            }
        }
    }
}
