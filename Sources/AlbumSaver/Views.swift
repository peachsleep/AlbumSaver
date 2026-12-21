import SwiftUI
import AppKit

@MainActor
final class Model: ObservableObject {
    let music = MusicBridge()
    let lyricsService = LyricsService()
    @Published var lyrics: [LyricLine] = []
    /// 找不到歌词 / 4 秒内没拿到歌词时把封面等整体平滑移到画面中心
    @Published var centerStage = false
    /// 暂停时点击左上角迷你条后, 在桌面层直接显示暂停中的播放画面(而不是全屏)
    @Published var showPausedCard = false
    @Published var colors: [Color] = Model.loadColors()
    static func loadColors() -> [Color] {
        guard let a = UserDefaults.standard.array(forKey: "lastColors") as? [[Double]], a.count == 9 else { return Palette.fallback }
        return a.map { Color(.sRGB, red: $0[0], green: $0[1], blue: $0[2]) }
    }
    static func saveColors(_ c: [Color]) {
        let a = c.map { col -> [Double] in
            let n = NSColor(col).usingColorSpace(.sRGB) ?? .gray
            return [Double(n.redComponent), Double(n.greenComponent), Double(n.blueComponent)]
        }
        UserDefaults.standard.set(a, forKey: "lastColors")
    }
    @Published var currentIndex = 0
    @Published var fade = 0.0   // 0=正常，1=曲末收敛
    private var hasShownFirst = false
    private var lyricsKey = ""
    private var lyricsTask: Task<Void, Never>?
    private var lyricsTimeoutTask: Task<Void, Never>?
    private var colorKey = ""
    private var tick: Timer?

    func start() {
        music.start()
        tick = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
    }

    private func update() {
        if let t = music.track, music.artworkKey != colorKey, let img = music.artwork {
            colorKey = music.artworkKey
            let c = Palette.mesh(from: img)
            if colorKey.isEmpty == false, UserDefaults.standard.object(forKey: "lastColors") != nil, !hasShownFirst {
                hasShownFirst = true; colors = c   // 启动后第一次直接用, 不从灰色渐变
            } else { withAnimation(.easeInOut(duration: 3)) { colors = c } }
            Model.saveColors(c)
        }
        if let t = music.track, t.key != lyricsKey {
            lyricsKey = t.key
            lyrics = []; currentIndex = 0
            lyricsTask?.cancel()
            lyricsTimeoutTask?.cancel()
            let key = t.key
            // 4 秒仍没有歌词就先按"无歌词"排版, 把封面整体移到中心; 之后歌词若晚到再平滑移回
            lyricsTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled, let self, self.lyricsKey == key, self.lyrics.isEmpty, !self.centerStage else { return }
                withAnimation(.easeInOut(duration: 0.8)) { self.centerStage = true }
            }
            lyricsTask = Task { let l = await lyricsService.lyrics(for: t)
                guard !Task.isCancelled, self.lyricsKey == t.key else { return }
                self.lyricsTimeoutTask?.cancel()
                if l.isEmpty {
                    if !self.centerStage { withAnimation(.easeInOut(duration: 0.8)) { self.centerStage = true } }
                } else {
                    withAnimation(.easeInOut(duration: 0.8)) {
                        self.lyrics = l
                        if self.centerStage { self.centerStage = false }
                    }
                }
            }
        }
        let pos = music.position + 0.15
        var idx = 0
        for (i, l) in lyrics.enumerated() where l.time <= pos { idx = i }
        if idx != currentIndex { currentIndex = idx }
        if let t = music.track, t.duration > 0 {
            let remain = t.duration - pos
            let f = (remain < 6 ? 1 - max(0, remain) / 6 : 0) * 0.35
            if abs(f - fade) > 0.02 { fade = f }
        }
    }
}

struct MeshBackground: View {
    let colors: [Color]
    var body: some View {
        // 静态网格渐变: 不再用 TimelineView 让 9 个控制点持续抖动。
        // 持续 30fps 重绘全屏金属渐变会常驻 80MB 左右 IOSurface 并持续占用 GPU/CPU;
        // 颜色切换仍由 Model.update 里的 withAnimation 平滑过渡。
        MeshGradient(width: 3, height: 3, points: [
            [0, 0], [0.5, 0], [1, 0],
            [0, 0.5], [0.5, 0.5], [1, 0.5],
            [0, 1], [0.5, 1], [1, 1]
        ], colors: colors)
        .ignoresSafeArea()
    }
}

struct ThinSlider: View {
    let value: Double          // 0...1
    var onChange: (Double) -> Void
    var onEnd: (Double) -> Void
    var height: CGFloat = 5
    @State private var dragging = false
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25))
                Capsule().fill(.white.opacity(0.9)).frame(width: max(0, min(1, value)) * g.size.width)
                    .animation(dragging ? nil : .linear(duration: 0.25), value: value)
            }
            .frame(height: dragging ? height * 1.6 : height)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { dragging = true; onChange(min(1, max(0, $0.location.x / g.size.width))) }
                .onEnded { dragging = false; onEnd(min(1, max(0, $0.location.x / g.size.width))) })
            .animation(.easeOut(duration: 0.15), value: dragging)
        }
        .frame(height: 18)
    }
}

struct ControlsView: View {
    @ObservedObject var music: MusicBridge
    let sc: CGFloat
    @State private var dragProgress: Double?
    private func fmt(_ s: Double) -> String {
        let t = Int(max(0, s)); return String(format: "%d:%02d", t / 60, t % 60)
    }
    var body: some View {
        VStack(spacing: 10 * sc) {
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let dur = max(music.track?.duration ?? 1, 1)
                let pos = min(dur, music.position)
                let p = dragProgress ?? pos / dur
                VStack(spacing: 2) {
                    ThinSlider(value: p, onChange: { dragProgress = $0 },
                               onEnd: { music.seek(to: $0 * dur); dragProgress = nil })
                    HStack {
                        Text(fmt(p * dur)); Spacer(); Text("-" + fmt(dur - p * dur))
                    }
                    .font(.system(size: max(10, 12 * sc)).monospacedDigit()).opacity(0.6)
                }
            }
            HStack(spacing: 28 * sc) {
                Button { music.previous() } label: { Image(systemName: "backward.fill") }
                Button { music.togglePlay() } label: {
                    Image(systemName: music.playing ? "pause.fill" : "play.fill").frame(width: 30 * sc)
                }
                .font(.system(size: 30 * sc))
                Button { music.next() } label: { Image(systemName: "forward.fill") }
            }
            .font(.system(size: 22 * sc))
            .buttonStyle(.plain)
            HStack(spacing: 8) {
                Image(systemName: "speaker.fill").font(.system(size: max(10, 12 * sc))).opacity(0.7)
                ThinSlider(value: music.volume / 100,
                           onChange: { music.adjustingVolume = true; music.setVolume($0 * 100) },
                           onEnd: { music.setVolume($0 * 100); music.adjustingVolume = false })
                Image(systemName: "speaker.wave.3.fill").font(.system(size: max(10, 12 * sc))).opacity(0.7)
            }
        }
        .foregroundStyle(.white)
    }
}

enum ViewStyle { case window, desktop, overlay }

/// 桌面壁纸用的边缘处理: 四周暗角 + 顶部(菜单栏)和底部(Dock)渐变压暗
struct DesktopScrim: View {
    let insets: EdgeInsets
    var body: some View {
        ZStack {
            EllipticalGradient(colors: [.clear, .black.opacity(0.5)], center: .center,
                               startRadiusFraction: 0.4, endRadiusFraction: 1.0)
            VStack(spacing: 0) {
                // 顶部渐变到菜单栏壁纸的深色(040507), 与菜单栏无缝衔接
                LinearGradient(stops: [.init(color: Color(red: 4/255, green: 5/255, blue: 7/255), location: 0),
                                       .init(color: Color(red: 4/255, green: 5/255, blue: 7/255).opacity(0.85), location: 0.3),
                                       .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)
                    .frame(height: insets.top + 160)
                Spacer(minLength: 0)
                LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                    .frame(height: insets.bottom + 140)
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }
}

struct NowPlayingView: View {
    @ObservedObject var m: Model
    @ObservedObject var music: MusicBridge
    var showControls = true
    var style: ViewStyle = .window
    var insets = EdgeInsets()
    var onControlsFrame: ((CGRect?) -> Void)? = nil
    @AppStorage(Appearance.musicBrightnessKey) private var musicBrightness = Appearance.defaultMusicBrightness

    var body: some View {
        let desk = style == .desktop
        let brightnessDim = (1 - min(1, max(0, musicBrightness / 100))) * (desk ? 1.0 : 0.6)
        ZStack {
            MeshBackground(colors: m.colors)
            Color.black.opacity(brightnessDim + m.fade)
                .animation(.linear(duration: 0.25), value: brightnessDim + m.fade)
            GeometryReader { geo in
                // 以整个屏幕/窗口为准: 设计稿 1440x900 整体缩放, 内容组放在正中
                let sc = max(0.3, min(1.0, min(geo.size.width / 1440, geo.size.height / 900))) * 0.82
                content(width: 1100, height: 900)
                    .frame(width: 1100, height: 900)
                    .scaleEffect(sc)
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
            }
            if desk { DesktopScrim(insets: insets) }
        }
    }

    private func content(width: CGFloat, height: CGFloat) -> some View {
        // 歌词栏宽度按 20pt 一档取整, 只有窗口比 16:10 更宽时才变宽, 拖动时极少重新换行
        // 歌词栏占满封面右侧的剩余宽度(上限 900); 整组内容在可用区域内水平居中
        // 整组内容(封面 + 间距 + 歌词栏)固定为 1100 设计点宽, 在整个屏幕正中。歌词栏固定宽度, 不随歌词内容变化
        let lw: CGFloat = 500
        return HStack(alignment: .center, spacing: 80) {
            VStack(alignment: .leading, spacing: 24) {
                // 封面保持原比例完整显示(不裁切不放大), 放进 520x520 方框里水平垂直居中,
                // 与下方居中的歌名/歌手/控制条共用同一条中轴线
                ZStack(alignment: .center) {
                    if let img = music.artwork {
                        Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                            .frame(width: 520, height: 520, alignment: .center)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .shadow(color: .black.opacity(0.5), radius: 40, y: 20)
                            .id(music.artworkKey)
                            .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.55), value: music.artworkKey)
                .frame(width: 520, height: 520, alignment: .center)
                .background(GeometryReader { g in Color.clear.onAppear { NSLog("AS frame cover \(g.frame(in: .global)) content=\(Int(width))x\(Int(height))") } })
                VStack(spacing: 4) {
                    Text(music.track?.name ?? "未在播放")
                        .font(.system(size: 28, weight: .bold)).lineLimit(2)
                    Text(music.track?.artist ?? "")
                        .font(.system(size: 20)).opacity(0.7).lineLimit(1)
                }
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .frame(width: 520, alignment: .center)
                .offset(y: 12)   // 往下挪一点, 离封面稍远、离控制条稍近(不改变整体布局)
                if style == .desktop {
                    // 桌面层: 控制条放回歌名下方、与封面等宽; 实际控件由独立面板绘制, 这里只占位并报告位置
                    Color.clear
                        .frame(width: DesktopControls.designSize.width, height: DesktopControls.designSize.height)
                        .background(GeometryReader { g in
                            Color.clear
                                .onAppear { onControlsFrame?(g.frame(in: .global)) }
                                .onChange(of: g.frame(in: .global)) { _, f in onControlsFrame?(f) }
                                .onDisappear { onControlsFrame?(nil) }
                        })
                }
                if showControls { ControlsView(music: music, sc: 1).frame(width: 520).transition(.opacity) }
            }
            .frame(width: 520)
            LyricsView(lines: m.lyrics, index: m.currentIndex, scale: 1)
                .frame(width: lw, height: height - 120)
                .background(GeometryReader { g in Color.clear.onAppear { NSLog("AS frame lyrics \(g.frame(in: .global)) lw=\(Int(lw))") } })
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.12),
                                             .init(color: .black, location: 0.88), .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
        }
        .frame(width: width, height: height, alignment: .center)
        // 无歌词时把整组内容(封面/歌名/控制)右移 290 设计点 = 整组居中到画面中心
        // (HStack 宽 520 + 80 + 500, 左栏中心距整组中心 290)
        .offset(x: m.centerStage ? 290 : 0)
        .animation(.easeInOut(duration: 0.8), value: m.centerStage)
    }
}

struct LineHeightKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

struct LyricsView: View {
    let lines: [LyricLine]
    let index: Int
    var scale: CGFloat = 1
    @State private var heights: [Int: CGFloat] = [:]
    private var spacing: CGFloat { 30 * scale }

    private func tops() -> [CGFloat] {
        var y: CGFloat = 0
        return lines.map { l in
            defer { y += (heights[l.id] ?? 60) + spacing }
            return y
        }
    }

    var body: some View {
        GeometryReader { geo in
            let tops = tops()
            let cur = min(max(index, 0), max(lines.count - 1, 0))
            let curMid = lines.isEmpty ? 0 : tops[cur] + (heights[cur] ?? 60) / 2
            let base = geo.size.height * 0.42 - curMid
            ZStack(alignment: .topLeading) {
                ForEach(lines) { l in
                    let d = l.id - index
                    VStack(alignment: .leading, spacing: 6 * scale) {
                        Text(l.text.isEmpty ? "♪" : l.text)
                            .font(.system(size: 36 * scale, weight: .bold))
                        if let tr = l.translation, !tr.isEmpty {
                            Text(tr).font(.system(size: 20 * scale, weight: .medium))
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(width: geo.size.width, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: LineHeightKey.self, value: [l.id: g.size.height])
                    })
                    .opacity(d == 0 ? 1 : (abs(d) > 6 ? 0 : 0.38))
                    .offset(y: tops[l.id] + base)
                    .animation(abs(d) <= 8 ? .spring(response: 0.7, dampingFraction: 0.88)
                        .delay(d >= 0 ? Double(min(d, 6)) * 0.05 : 0) : nil, value: index)
                    .animation(abs(d) <= 8 ? .easeInOut(duration: 0.5) : nil, value: d == 0)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .clipped()
            .onPreferenceChange(LineHeightKey.self) { heights = $0 }
        }
        .allowsHitTesting(false)
    }
}
