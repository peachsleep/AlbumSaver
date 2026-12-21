import Foundation
import AppKit
import Combine
import MediaRemoteBridge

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
    @Published private(set) var activePlatform: MusicPlatform?

    private(set) var basePosition: Double = 0
    private(set) var baseTime = Date()

    var position: Double {
        let dur = track?.duration ?? 0
        let p = playing ? basePosition + Date().timeIntervalSince(baseTime) : basePosition
        return dur > 0 ? min(max(0, p), dur) : max(0, p)
    }

    private let settings = PlatformSettings.shared
    private let runner = AppleScriptRunner()
    private let mediaQueue = DispatchQueue(label: "local.albumsaver.media", qos: .userInitiated, attributes: .concurrent)
    private var timer: Timer?
    private var bag = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []
    private var pollInFlight = false
    private var pollGeneration = 0
    private var snapshots: [MusicPlatform: PlatformSnapshot] = [:]
    private var focusPlatform: MusicPlatform?
    private var pollDebounce: DispatchWorkItem?
    /// 切歌瞬间 QQ音乐/网易云 可能短暂清空正在播放信息或返回一次暂停: 记录起始时间做延迟确认, 避免界面闪回封面墙
    private var missingSince: [MusicPlatform: Date] = [:]
    private var pausePendingSince: [MusicPlatform: Date] = [:]
    /// 切歌加载中: 平台已经给出新曲目信息但暂时还没开始播放(playing=false), 先保持旧播放画面
    private var switchPendingSince: [MusicPlatform: Date] = [:]
    /// 用户刚点了播放/暂停: 在平台真正跟上之前, 用目标状态覆盖旧轮询结果, 避免界面被旧状态弹回去
    private var commandPlayState: [MusicPlatform: (value: Bool, since: Date)] = [:]
    private let missingGrace: TimeInterval = 5.0
    private let pauseConfirmGrace: TimeInterval = 1.3
    private let switchGrace: TimeInterval = 5.0
    private let commandGrace: TimeInterval = 3.0

    // 各平台封面内存缓存
    private var artCache: [String: NSImage] = [:]
    private var artOrder: [String] = []
    private var artInFlight = Set<String>()
    private var artAttempts: [String: Int] = [:]
    private var artDesiredKey = ""
    private let artMaxAttempts = 5
    private let artCacheLimit = 16

    private enum MediaCommand {
        case play, pause, nextTrack, previousTrack, seek(Double)

        var debugName: String {
            switch self {
            case .play: return "play"
            case .pause: return "pause"
            case .nextTrack: return "next"
            case .previousTrack: return "previous"
            case .seek(let t): return "seek(\(t))"
            }
        }
    }

    /// QQ音乐 被其他应用抢占媒体控制且尚未授权辅助功能时, 避免重复弹窗
    private var qqBlockedPromptAt: Date?

    func start() {
        let center = DistributedNotificationCenter.default()
        observers.append(center.addObserver(
            forName: .init("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.requestPoll(delay: 0.12) }
            })
        let wsCenter = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard let bid = app?.bundleIdentifier,
                      MusicPlatform.allCases.contains(where: { $0.bundleID == bid }) else { return }
                MainActor.assumeIsolated { self?.requestPoll(delay: 0.15) }
            })
        }
        settings.$order.dropFirst().sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 调整优先级后立即按新顺序重新选择(包括暂停中的平台)
                self.focusPlatform = nil
                self.reevaluateSelection()
            }
        }.store(in: &bag)

        poll()
        // 如果 QQ音乐/网易云 正在运行, 提前把 perl helper 拉起来, 避免第一轮轮询因进程冷启动超时
        if NSWorkspace.shared.runningApplications.contains(where: {
            $0.bundleIdentifier == MusicPlatform.qqMusic.bundleID || $0.bundleIdentifier == MusicPlatform.netease.bundleID
        }) {
            DispatchQueue.global(qos: .userInitiated).async { MediaRemoteHelper.shared.warmUp() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func requestPoll(delay: TimeInterval = 0.12) {
        pollDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.poll() }
        }
        pollDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func pollLater(_ seconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    /// 一次轮询: 同时查询所有正在运行的平台, 等全部返回后在主线程一次性决定显示哪个,
    /// 避免中间状态造成界面在平台之间来回闪。
    func poll() {
        guard !pollInFlight else { return }
        pollInFlight = true
        pollGeneration += 1
        let gen = pollGeneration
        let collector = PollCollector()
        let group = DispatchGroup()

        var runningBundles = Set<String>()
        for app in NSWorkspace.shared.runningApplications {
            if let b = app.bundleIdentifier { runningBundles.insert(b) }
        }
        var scriptableRunning = false

        for platform in [MusicPlatform.appleMusic, .spotify] {
            if runningBundles.contains(platform.bundleID) {
                scriptableRunning = true
                group.enter()
                runner.run(PlayerScripts.infoScript(for: platform)) { d in
                    let snap = PlayerScripts.parse(platform: platform, d)
                    collector.set(snap, for: platform)
                    collector.setVolume(snap.volume)
                    group.leave()
                }
            } else {
                collector.set(.notRunning, for: platform)
            }
        }
        if !scriptableRunning {
            group.enter()
            runner.run(PlayerScripts.volumeOnly) { d in
                if let d {
                    let v = d.doubleValue != 0 ? d.doubleValue : Double(d.int32Value)
                    collector.setVolume(v)
                }
                group.leave()
            }
        }
        for platform in [MusicPlatform.qqMusic, .netease] {
            if runningBundles.contains(platform.bundleID) {
                group.enter()
                let p = platform
                mediaQueue.async {
                    let snap = MediaRemoteAdapter.probe(p)
                    collector.set(snap, for: p)
                    group.leave()
                }
            } else {
                collector.set(.notRunning, for: platform)
            }
        }

        group.notify(queue: .main) { [weak self] in
            MainActor.assumeIsolated { self?.finishPoll(collector, generation: gen) }
        }
    }

    private func finishPoll(_ collector: PollCollector, generation: Int) {
        pollInFlight = false
        guard generation == pollGeneration else { return }
        if !ready { ready = true }
        let raw = collector.take()
        var results: [MusicPlatform: PlatformSnapshot] = [:]
        let now = Date()
        for (p, rawSnap) in raw.results {
            var s = rawSnap
            let old = snapshots[p]
            // ⓪ 刚发出的播放/暂停命令: 平台还没处理完时可能仍返回旧状态, 用命令目标状态覆盖, 防止界面弹回
            if let cmd = commandPlayState[p] {
                if s.playing == cmd.value || now.timeIntervalSince(cmd.since) > commandGrace {
                    commandPlayState[p] = nil
                } else {
                    s.playing = cmd.value
                }
            }
            // ① 曲目信息暂时缺失(切歌清空/查询超时): 5 秒内沿用上一首的播放中状态, 超时才回退到"未播放"画面
            if s.running, s.track == nil {
                if !p.isScriptable, let o = old, o.running, o.track != nil, o.playing {
                    let since = missingSince[p] ?? now
                    missingSince[p] = since
                    if now.timeIntervalSince(since) < missingGrace { continue }
                }
                missingSince[p] = nil
            } else {
                missingSince[p] = nil
            }
            // ②a 切歌加载: 曲目已换成新的但平台暂时报告暂停(缓冲中), 在 switchGrace 内保持旧播放画面,
            //     不要让界面先闪到封面墙/未播放再跳回播放画面
            if !p.isScriptable, s.running, !s.playing, let nt = s.track, !nt.name.isEmpty,
               let o = old, o.running, o.playing, let ot = o.track, ot != nt {
                let since = switchPendingSince[p] ?? now
                switchPendingSince[p] = since
                if now.timeIntervalSince(since) < switchGrace { continue }
                switchPendingSince[p] = nil
                pausePendingSince[p] = nil
            } else {
                switchPendingSince[p] = nil
                // ②b 播放中同一首歌短暂返回"暂停"(切歌瞬间): 延迟确认, 持续超过 pauseConfirmGrace 才当作暂停
                if !p.isScriptable, s.running, !s.playing, let t = s.track, !t.name.isEmpty,
                   let o = old, o.running, o.playing, o.track != nil {
                    if let since = pausePendingSince[p] {
                        if now.timeIntervalSince(since) < pauseConfirmGrace {
                            pausePendingSince[p] = since
                            continue
                        }
                        pausePendingSince[p] = nil
                    } else {
                        pausePendingSince[p] = now
                        continue
                    }
                } else if s.playing || !s.running || s.track == nil {
                    pausePendingSince[p] = nil
                }
            }
            results[p] = s
        }
        var startedPlaying: [MusicPlatform] = []
        for (p, s) in results {
            let old = snapshots[p]
            snapshots[p] = s
            // 新开始播放/切歌的平台优先显示; 多个同时开始则按设置顺序挑一个
            if s.playing, let t = s.track, !t.name.isEmpty,
               !(old?.playing == true && old?.track == t) {
                startedPlaying.append(p)
            }
        }
        if let p = settings.order.first(where: { startedPlaying.contains($0) }) {
            focusPlatform = p
        }
        if let v = raw.volume, !adjustingVolume, abs(v - volume) > 0.01 {
            volume = v
        }
        reevaluateSelection()
    }

    /// 选择当前显示的平台:
    /// - 有平台在播放: 保持最近开始播放的那个; 否则按设置里的顺序优先级挑在播放的平台
    /// - 没有平台播放: 保持上一次在播放的平台(暂停后迷你条继续显示它); 它关闭后再按顺序选暂停中的平台
    private func reevaluateSelection() {
        let order = settings.order
        func hasTrack(_ p: MusicPlatform) -> Bool {
            guard let s = snapshots[p], s.running, let t = s.track, !t.name.isEmpty else { return false }
            return true
        }
        let playingPlatforms = order.filter { p in snapshots[p]?.playing == true && hasTrack(p) }
        let pausedPlatforms = order.filter { p in hasTrack(p) && snapshots[p]?.playing != true }
        let anyRunning = MusicPlatform.allCases.contains { snapshots[$0]?.running == true }

        // 有平台在播放: 优先保持当前正在播放的平台(最近开始播放的那个);
        // 当前平台没在播放时按设置顺序挑优先级最高的在播放平台
        if let f = focusPlatform, playingPlatforms.contains(f), let s = snapshots[f] {
            apply(platform: f, snapshot: s)
            return
        }
        if let p = playingPlatforms.first, let s = snapshots[p] {
            focusPlatform = p
            apply(platform: p, snapshot: s)
            return
        }
        if let f = focusPlatform, pausedPlatforms.contains(f), let s = snapshots[f] {
            apply(platform: f, snapshot: s)
            return
        }
        if let p = pausedPlatforms.first, let s = snapshots[p] {
            focusPlatform = p
            apply(platform: p, snapshot: s)
            return
        }
        // 没有可显示的运行中平台: 保留上一次曲目供迷你条继续操作, 只更新运行/播放状态
        if musicRunning != anyRunning { musicRunning = anyRunning }
        if playing {
            basePosition = position
            baseTime = Date()
            playing = false
        }
    }

    private func apply(platform p: MusicPlatform, snapshot s: PlatformSnapshot) {
        guard let newTrack = s.track else { return }
        let newPlaying = s.playing
        let dt = newPlaying ? max(0, Date().timeIntervalSince(s.capturedAt)) : 0
        var pos = max(0, s.position + dt)
        if newTrack.duration > 0 { pos = min(pos, newTrack.duration) }

        if activePlatform != p {
            activePlatform = p
            NSLog("AS active platform \(p.rawValue) track=\(newTrack.name)")
        }
        if musicRunning != true { musicRunning = true }
        if playing != newPlaying { playing = newPlaying }
        if track != newTrack { track = newTrack }
        basePosition = pos
        baseTime = Date()
        updateArtwork(for: p, snapshot: s)
    }

    // MARK: - 封面

    private func artworkCacheKey(for platform: MusicPlatform, track: TrackInfo) -> String {
        let album = track.albumKey.isEmpty ? track.name : track.albumKey
        return "\(platform.rawValue)|\(album)"
    }

    private func updateArtwork(for platform: MusicPlatform, snapshot s: PlatformSnapshot) {
        guard let t = s.track else { return }
        let key = artworkCacheKey(for: platform, track: t)
        artDesiredKey = key
        if let cached = artCache[key] {
            if artworkKey != key {
                artwork = cached
                artworkKey = key
            }
            return
        }
        if artInFlight.contains(key) { return }
        if artAttempts[key, default: 0] >= artMaxAttempts {
            let noneKey = "none|\(key)"
            if artworkKey != noneKey {
                artwork = nil
                artworkKey = noneKey
            }
            return
        }
        artInFlight.insert(key)
        fetchArtwork(platform: platform, track: t, snapshot: s, key: key) { [weak self] img in
            guard let self else { return }
            self.artInFlight.remove(key)
            if let img {
                self.artAttempts[key] = nil
                self.storeArtwork(img, for: key)
                if self.artDesiredKey == key {
                    self.artwork = img
                    self.artworkKey = key
                }
            } else {
                let n = self.artAttempts[key, default: 0] + 1
                self.artAttempts[key] = n
                if self.artDesiredKey == key, n >= self.artMaxAttempts {
                    self.artwork = nil
                    self.artworkKey = "none|\(key)"
                }
            }
        }
    }

    private func storeArtwork(_ img: NSImage, for key: String) {
        artCache[key] = img
        artOrder.removeAll { $0 == key }
        artOrder.append(key)
        while artOrder.count > artCacheLimit {
            let old = artOrder.removeFirst()
            artCache.removeValue(forKey: old)
            artAttempts.removeValue(forKey: old)
        }
    }

    /// 回调始终在主线程调用; 切换平台/曲目时保留旧封面直到新封面下载完成, 交给 SwiftUI 做淡入淡出
    private func fetchArtwork(platform: MusicPlatform, track: TrackInfo, snapshot: PlatformSnapshot, key: String, completion: @escaping (NSImage?) -> Void) {
        switch platform {
        case .appleMusic:
            let script = """
            if application "Music" is not running then return {}
            tell application "Music"
              try
                set t to current track
                set a to artist of t
                set al to album of t
                return {a, al, raw data of artwork 1 of t}
              on error
                return {}
              end try
            end tell
            """
            runner.run(script) { d in
                var image: NSImage?
                if let d, d.numberOfItems >= 3,
                   let a = d.atIndex(1)?.stringValue, let al = d.atIndex(2)?.stringValue,
                   "\(a)|\(al)" == track.albumKey,
                   let data = d.atIndex(3)?.data, !data.isEmpty {
                    image = NSImage(data: data)
                }
                Task { @MainActor in completion(image) }
            }
        case .spotify:
            if let data = snapshot.artworkData, let img = NSImage(data: data) {
                completion(img)
                return
            }
            guard let url = snapshot.artworkURL else { completion(nil); return }
            Task {
                var req = URLRequest(url: url, timeoutInterval: 10)
                req.setValue("AlbumSaver/0.1 (personal use)", forHTTPHeaderField: "User-Agent")
                let data = (try? await URLSession.shared.data(for: req))?.0
                let img = data.flatMap { NSImage(data: $0) }
                completion(img)
            }
        case .qqMusic:
            let bundle = platform.bundleID
            mediaQueue.async {
                var image: NSImage?
                if let data = snapshot.artworkData, let img = NSImage(data: data) { image = img }
                if image == nil, let r = MediaRemoteHelper.shared.query(bundleID: bundle, includeArtwork: true),
                   r.hasInfo, let data = r.artworkData, !data.isEmpty,
                   r.title == track.name,
                   (track.artist.isEmpty || r.artist == track.artist),
                   (snapshot.uniqueID == nil || snapshot.uniqueID!.isEmpty || r.trackIdentifier == snapshot.uniqueID || r.trackIdentifier.isEmpty),
                   let img = NSImage(data: data) {
                    image = img
                }
                DispatchQueue.main.async { completion(image) }
            }
        case .netease:
            // 网易云 MediaRemote 封面只有 100x100, 先用公开接口取同一首歌的高清专辑封面;
            // 匹配不到/网络失败再退回 MediaRemote 的低清图, 保证至少有图
            Task { [weak self] in
                if let hi = await NeteaseArtwork.highRes(track: track) {
                    completion(hi)
                    return
                }
                guard let self else { completion(nil); return }
                let bundle = platform.bundleID
                self.mediaQueue.async {
                    var image: NSImage?
                    if let data = snapshot.artworkData, let img = NSImage(data: data) { image = img }
                    if image == nil, let r = MediaRemoteHelper.shared.query(bundleID: bundle, includeArtwork: true),
                       r.hasInfo, let data = r.artworkData, !data.isEmpty,
                       r.title == track.name,
                       (track.artist.isEmpty || r.artist == track.artist),
                       (snapshot.uniqueID == nil || snapshot.uniqueID!.isEmpty || r.trackIdentifier == snapshot.uniqueID || r.trackIdentifier.isEmpty),
                       let img = NSImage(data: data) {
                        image = img
                    }
                    DispatchQueue.main.async { completion(image) }
                }
            }
        }
    }

    // MARK: - 控制

    private func isRunning(_ p: MusicPlatform) -> Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == p.bundleID }
    }

    private func sendScript(_ p: MusicPlatform, _ command: String) {
        let target = p == .appleMusic ? "application \"Music\"" : "application \"Spotify\""
        let src = "if \(target) is running then tell \(target) to \(command)"
        runner.run(src) { [weak self] _ in
            Task { @MainActor in self?.pollLater(0.2) }
        }
    }

    /// 控制 QQ音乐 / 网易云音乐。注意: 绝不能无条件走 MediaRemote 定向命令 --
    /// macOS 15.4+ 会把第三方的 MediaRemote 控制命令转交给系统当前选中的「正在播放」应用,
    /// 当 Bilibili / 浏览器等正在占用媒体控制时, 那样会控制到它们身上而不是音乐平台。
    private func sendMedia(_ cmd: MediaCommand, to p: MusicPlatform) {
        guard isRunning(p) else { return }
        switch p {
        case .netease:
            sendNetease(cmd)
        case .qqMusic:
            controlQQMusic(cmd)
        case .appleMusic, .spotify:
            break
        }
    }

    // MARK: 网易云音乐: orpheus:// URL Scheme 直接发给客户端, 不受系统"正在播放"归属影响

    private func sendNetease(_ cmd: MediaCommand) {
        let payload: [String: Any]
        switch cmd {
        case .play: payload = ["cmd": "resume"]
        case .pause: payload = ["cmd": "pause"]
        case .nextTrack: payload = ["cmd": "next"]
        case .previousTrack: payload = ["cmd": "previous"]
        case .seek(let t): payload = ["cmd": "seek", "value": max(0, t)]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let url = URL(string: "orpheus://" + data.base64EncodedString()) else {
            NSLog("AS netease orpheus build failed \(cmd.debugName)")
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        NSWorkspace.shared.open(url, configuration: cfg) { [weak self] _, err in
            if let err { NSLog("AS netease orpheus failed \(cmd.debugName): \(err)") }
            Task { @MainActor in
                self?.pollLater(0.3)
                self?.pollLater(0.9)
            }
        }
    }

    // MARK: QQ音乐

    /// 真正通过 MediaRemote 给 QQ音乐 发命令(调用前必须确认系统当前选中的「正在播放」应用就是 QQ音乐)。
    nonisolated private func sendQQMediaRemote(_ cmd: MediaCommand, bundle: String) -> Bool {
        guard ASMediaRemote.isAvailable else { return false }
        let ok: Bool
        switch cmd {
        case .play: ok = ASMediaRemote.play(bundleID: bundle)
        case .pause: ok = ASMediaRemote.pause(bundleID: bundle)
        case .nextTrack: ok = ASMediaRemote.nextTrack(bundleID: bundle)
        case .previousTrack: ok = ASMediaRemote.previousTrack(bundleID: bundle)
        case .seek(let t): ok = ASMediaRemote.seek(bundleID: bundle, toTime: t)
        }
        if !ok { NSLog("AS QQ media command failed \(cmd.debugName)") }
        return ok
    }

    private func controlQQMusic(_ cmd: MediaCommand) {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: MusicPlatform.qqMusic.bundleID).first else { return }
        let pid = app.processIdentifier
        let bundle = MusicPlatform.qqMusic.bundleID

        if case .seek = cmd {
            // 进度跳转没有对应菜单项: 只有系统当前选中的正是 QQ音乐时, MediaRemote 定向命令才会真正送达 QQ音乐
            mediaQueue.async { [weak self] in
                var ok = false
                if MediaRemoteHelper.shared.nowPlayingPID() == pid, let self {
                    ok = self.sendQQMediaRemote(cmd, bundle: bundle)
                }
                if !ok { NSLog("AS QQ seek skipped (not elected or failed) qq=\(pid)") }
                Task { @MainActor in self?.pollLater(0.25) }
            }
            return
        }

        let menuItem: QQMusicMenuControl.Item
        switch cmd {
        case .play, .pause: menuItem = .playPause
        case .nextTrack: menuItem = .next
        case .previousTrack: menuItem = .previous
        case .seek: return
        }

        if QQMusicMenuControl.isTrusted {
            // 有辅助功能权限: 直接按 QQ音乐 菜单栏「播放控制」里的菜单项, 命令一定落在 QQ音乐 自己身上
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var ok = false
                // 冷启动 QQ音乐 时菜单栏可能还没建好, 稍等重试几次
                for attempt in 0..<4 {
                    if QQMusicMenuControl.press(menuItem, pid: pid) { ok = true; break }
                    if attempt < 3 { Thread.sleep(forTimeInterval: 0.4) }
                }
                if !ok {
                    // 菜单结构异常时兜底: 若系统当前选中的正是 QQ音乐, MediaRemote 命令仍能送达
                    if let self, MediaRemoteHelper.shared.nowPlayingPID() == pid {
                        ok = self.sendQQMediaRemote(cmd, bundle: bundle)
                    }
                    NSLog("AS QQ menu press failed \(menuItem.debugName), fallback media=\(ok) pid=\(pid)")
                }
                Task { @MainActor in
                    self?.pollLater(0.25)
                    self?.pollLater(0.9)
                }
            }
            return
        }

        // 没有辅助功能权限: 先看系统当前选中的「正在播放」应用是不是 QQ音乐 自己;
        // 是的话 MediaRemote 定向命令(即使被系统重定向)也会落到 QQ音乐; 不是的话绝不发送, 避免控制到 Bilibili 等应用
        mediaQueue.async { [weak self] in
            let elected = MediaRemoteHelper.shared.nowPlayingPID()
            if elected == pid {
                if let self { _ = self.sendQQMediaRemote(cmd, bundle: bundle) }
                Task { @MainActor in self?.pollLater(0.25) }
            } else {
                NSLog("AS QQ control blocked (elected=\(elected) qq=\(pid)), need Accessibility")
                Task { @MainActor in self?.notifyQQControlBlocked(cmd) }
            }
        }
    }

    /// QQ音乐 命令被系统重定向挡住: 回滚乐观状态并提示授权辅助功能
    @MainActor
    private func notifyQQControlBlocked(_ cmd: MediaCommand) {
        commandPlayState.removeValue(forKey: .qqMusic)
        if var snap = snapshots[.qqMusic] {
            switch cmd {
            case .play: snap.playing = false
            case .pause: snap.playing = true
            case .nextTrack, .previousTrack, .seek: break
            }
            snapshots[.qqMusic] = snap
            if activePlatform == .qqMusic {
                basePosition = position
                baseTime = Date()
                playing = snap.playing
            }
        }
        let now = Date()
        if let t = qqBlockedPromptAt, now.timeIntervalSince(t) < 15 { return }
        qqBlockedPromptAt = now
        pollLater(0.05)
        QQMusicControlNotice.showBlockedAlert()
    }

    func next() {
        guard let p = activePlatform else { return }
        if !isRunning(p) { performFromMini(.next); return }
        if p.isScriptable { sendScript(p, "next track") }
        else { sendMedia(.nextTrack, to: p) }
    }

    func previous() {
        guard let p = activePlatform else { return }
        if !isRunning(p) { performFromMini(.previous); return }
        if p.isScriptable { sendScript(p, "previous track") }
        else { sendMedia(.previousTrack, to: p) }
    }

    /// 对 QQ音乐/网易云 记录用户刚点的目标播放状态, 同时更新本地快照, 避免轮询里的旧状态把界面弹回去
    private func setOptimisticPlaying(_ p: MusicPlatform, _ value: Bool) {
        if var snap = snapshots[p] {
            snap.playing = value
            snapshots[p] = snap
        }
        commandPlayState[p] = (value, Date())
    }

    func togglePlay() {
        guard let p = activePlatform else { return }
        if !isRunning(p) { performFromMini(.playPause); return }
        basePosition = position
        baseTime = Date()
        playing.toggle()
        if p.isScriptable {
            sendScript(p, "playpause")
        } else {
            setOptimisticPlaying(p, playing)
            sendMedia(playing ? .play : .pause, to: p)
        }
    }

    func seek(to s: Double) {
        guard let p = activePlatform else { return }
        basePosition = s
        baseTime = Date()
        if p.isScriptable { sendScript(p, "set player position to \(s)") }
        else { sendMedia(.seek(s), to: p) }
    }

    func setVolume(_ v: Double) {
        volume = v
        runner.run("set volume output volume \(Int(v))") { _ in }
    }

    /// 从桌面迷你窗操作: 当前平台没运行时先启动它再执行; 上一首/下一首会确保开始播放, 之后恢复轮询
    func performFromMini(_ action: MiniPlaybackAction) {
        guard let p = activePlatform else { return }
        let running = isRunning(p)

        if p.isScriptable {
            if action == .playPause, running {
                togglePlay()
                return
            }
            let target = p == .appleMusic ? "application \"Music\"" : "application \"Spotify\""
            let body: String
            switch action {
            case .previous: body = "try\n    previous track\n  end try\n  play"
            case .next: body = "try\n    next track\n  end try\n  play"
            case .playPause: body = "play"
            }
            let src = "tell \(target)\n  \(body)\nend tell"
            runner.run(src) { [weak self] _ in
                Task { @MainActor in
                    self?.pollLater(0.25)
                    self?.pollLater(0.9)
                    self?.pollLater(1.7)
                }
            }
            return
        }

        // MediaRemote 平台(QQ音乐 / 网易云音乐)
        if running {
            if action == .playPause {
                basePosition = position; baseTime = Date()
                if playing {
                    playing = false
                    setOptimisticPlaying(p, false)
                    sendMedia(.pause, to: p)
                } else {
                    playing = true
                    setOptimisticPlaying(p, true)
                    sendMedia(.play, to: p)
                }
            } else {
                sendMedia(action == .next ? .nextTrack : .previousTrack, to: p)
            }
            return
        }

        launchPlatform(p) { [weak self] in
            guard let self else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in
                guard let self else { return }
                switch action {
                case .playPause:
                    self.sendMedia(.play, to: p)
                    if p == .netease {
                        // 网易云刚启动时 CEF 页面还没注册消息处理器, 第一条 orpheus 可能丢失; resume 是幂等的, 补发两次
                        for delay in [0.9, 1.9] {
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                                self?.sendMedia(.play, to: p)
                            }
                        }
                    }
                case .next:
                    self.sendMedia(.nextTrack, to: p)
                    if p == .netease {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.sendMedia(.play, to: p) }
                    }
                case .previous:
                    self.sendMedia(.previousTrack, to: p)
                    if p == .netease {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.sendMedia(.play, to: p) }
                    }
                }
            }
        }
    }

    private func launchPlatform(_ p: MusicPlatform, completion: @escaping () -> Void) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: p.bundleID) else {
            NSLog("AS platform app not found: \(p.bundleID)")
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, err in
            if let err { NSLog("AS launch \(p.bundleID) failed: \(err)") }
            DispatchQueue.main.async { completion() }
        }
    }
}
