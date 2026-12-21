import SwiftUI
import AppKit
import QuartzCore
import Combine

@MainActor
final class WallModel: ObservableObject {
    @Published var covers: [Cover] = []
    @Published var loading = false
    /// 正在完整刷新封面墙(设置里刷新/换平台自动刷新), 用于界面显示等待反馈
    @Published var refreshing = false
    private let lib = CoverLibrary()
    private let settings = WallSettings.shared
    private var loadTask: Task<Void, Never>?
    private var warmTask: Task<Void, Never>?
    private var loadGeneration = 0
    /// 当前这次显示使用的有效来源顺序(可能是按在线平台提升后的顺序)
    private var currentOrder: [WallSource] = []
    private var currentBoosted: Set<WallSource> = []
    private var appliedOrder: [WallSource] = []
    private var sourceCounts: [WallSource: Int] = [:]
    private var bag = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []
    private weak var music: MusicBridge?

    func loadIfNeeded() {
        guard covers.isEmpty, !loading else { return }
        let running = WallSettings.runningPlatforms()
        startLoad(order: WallSettings.effectiveOrder(base: settings.baseOrder, activePlatform: music?.activePlatform, running: running),
                  boosted: WallSettings.boostedSources(activePlatform: music?.activePlatform, running: running),
                  fullRefresh: false)
    }

    /// 手动刷新(设置页按钮 / 导入图片后): 按当前有效顺序重新取一次封面
    func reload() {
        let running = WallSettings.runningPlatforms()
        startLoad(order: WallSettings.effectiveOrder(base: settings.baseOrder, activePlatform: music?.activePlatform, running: running),
                  boosted: WallSettings.boostedSources(activePlatform: music?.activePlatform, running: running),
                  fullRefresh: true)
    }

    /// 跟随当前音乐播放平台: 平台变化导致有效来源顺序变化时自动调整封面墙
    func bind(music: MusicBridge) {
        self.music = music
        music.$activePlatform
            .combineLatest(music.$musicRunning)
            .sink { [weak self] active, _ in
                Task { @MainActor in self?.platformContextChanged(active: active) }
            }
            .store(in: &bag)
        // 另一个音乐平台启动/退出也会改变"在线平台数量"，从而影响是否按单平台提升
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            let token = ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard let bid = app?.bundleIdentifier,
                      MusicPlatform.allCases.contains(where: { $0.bundleID == bid }) else { return }
                Task { @MainActor in
                    guard let self else { return }
                    self.platformContextChanged(active: self.music?.activePlatform)
                }
            }
            observers.append(token)
        }
    }

    private func platformContextChanged(active: MusicPlatform?) {
        let running = WallSettings.runningPlatforms()
        let newOrder = WallSettings.effectiveOrder(base: settings.baseOrder, activePlatform: active, running: running)
        let newBoosted = WallSettings.boostedSources(activePlatform: active, running: running)
        guard newOrder != currentOrder || newBoosted != currentBoosted else { return }
        guard !covers.isEmpty || loading else {
            currentOrder = newOrder
            currentBoosted = newBoosted
            return
        }
        NSLog("AS wall platform change -> reload order=\(newOrder.map(\.rawValue)) boosted=\(newBoosted.map(\.rawValue))")
        startLoad(order: newOrder, boosted: newBoosted, fullRefresh: true)
    }

    /// 设置里调整顺序后, 判断新的有效顺序是否真的会改变当前显示的专辑墙
    func wouldChangeDisplay(with newOrder: [WallSource]) -> Bool {
        guard !covers.isEmpty, !appliedOrder.isEmpty else { return false }
        if newOrder == appliedOrder { return false }
        guard !sourceCounts.isEmpty else { return true }
        func contributors(_ order: [WallSource]) -> [WallSource] {
            order.filter { (sourceCounts[$0] ?? 0) > 0 }
        }
        return contributors(appliedOrder) != contributors(newOrder)
    }

    private func summary(_ cs: [Cover]) -> String {
        let counts = Dictionary(grouping: cs, by: \.source).mapValues(\.count)
        return counts.map { "\($0.key.rawValue)=\($0.value)" }.sorted().joined(separator: ",")
    }

    private func startLoad(order: [WallSource], boosted: Set<WallSource>, fullRefresh: Bool) {
        if loading && !fullRefresh { return }
        loading = true
        refreshing = fullRefresh
        loadGeneration += 1
        let gen = loadGeneration
        loadTask?.cancel()
        warmTask?.cancel()
        currentOrder = order
        currentBoosted = boosted
        appliedOrder = order
        NSLog("AS wall load begin gen=\(gen) full=\(fullRefresh) order=\(order.map(\.rawValue)) boosted=\(boosted.map(\.rawValue))")
        loadTask = Task { [weak self] in
            guard let self else { return }
            if fullRefresh {
                // 先按新顺序显示已缓存封面(即时反馈), 再完整拉取并更新
                let quick = await self.lib.loadQuick(limit: 96, order: order)
                if Task.isCancelled || self.loadGeneration != gen { return }
                if !quick.isEmpty { self.covers = quick }
                let cs = await self.lib.load(order: order, boosted: boosted)
                if Task.isCancelled || self.loadGeneration != gen { return }
                self.covers = cs
                self.sourceCounts = Dictionary(grouping: cs, by: \.source).mapValues(\.count)
                NSLog("AS wall refreshed \(cs.count) covers; by source: \(self.summary(cs))")
                self.loading = false
                self.refreshing = false
                self.loadTask = nil
                return
            }
            // 首次展示: 先看磁盘里已有的缩略图
            let quick = await self.lib.loadQuick(limit: 96, order: order)
            if Task.isCancelled || self.loadGeneration != gen { return }
            if !quick.isEmpty {
                // 封面墙一旦显示出来就不再自动替换: 后台把剩余封面写入磁盘缓存并统计来源, 不回写当前显示
                self.covers = quick
                self.loading = false
                self.loadTask = nil
                self.warmTask?.cancel()
                self.warmTask = Task { [weak self] in
                    guard let self else { return }
                    let cs = await self.lib.load(order: order, boosted: boosted)
                    if Task.isCancelled || self.loadGeneration != gen { return }
                    self.sourceCounts = Dictionary(grouping: cs, by: \.source).mapValues(\.count)
                    NSLog("AS wall warm cache \(cs.count) covers; by source: \(self.summary(cs))")
                }
                NSLog("AS wall shown from cache \(quick.count) covers; warming cache in background")
                return
            }
            // 本地缓存为空时等完整结果, 一次显示到位
            let cs = await self.lib.load(order: order, boosted: boosted)
            if Task.isCancelled || self.loadGeneration != gen { return }
            self.covers = cs
            self.sourceCounts = Dictionary(grouping: cs, by: \.source).mapValues(\.count)
            NSLog("AS wall loaded \(cs.count) covers; by source: \(self.summary(cs))")
            self.loading = false
            self.refreshing = false
            self.loadTask = nil
        }
    }

    /// 取消正在进行的封面加载/下载(例如退出 App 时)
    func cancelLoading() {
        loadGeneration += 1
        loadTask?.cancel()
        warmTask?.cancel()
        loadTask = nil
        warmTask = nil
        loading = false
    }

    func importImages(_ urls: [URL]) {
        Task {
            _ = await lib.importImages(urls)
            self.reload()
        }
    }
}

struct CoverWallView: View {
    @ObservedObject var wall: WallModel
    var style: ViewStyle = .window
    var insets = EdgeInsets()
    @AppStorage(Appearance.wallBrightnessKey) private var wallBrightness = Appearance.defaultWallBrightness

    /// 桌面壁纸模式用设置里的亮度(默认 50% 对应原来的 0.5 压暗); 窗口/全屏保持较轻压暗
    private var dimOpacity: Double {
        let b = min(1, max(0, wallBrightness / 100))
        return (1 - b) * (style == .desktop ? 1.0 : 0.36)
    }

    static func coprimeStride(_ n: Int) -> Int {
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        var s = 5
        while gcd(s, max(n, 1)) != 1 { s += 1 }
        return s
    }

    var body: some View {
        ZStack {
            Color.black
            if wall.covers.isEmpty {
                VStack(spacing: 10) {
                    if wall.loading { ProgressView().controlSize(.small).tint(.white) }
                    Text(wall.loading ? "正在加载封面，可能需要 1–3 分钟，请耐心等待…" : "没有可用封面")
                        .foregroundStyle(.white.opacity(0.5))
                }
            } else {
                ScrollingCoverWall(covers: wall.covers)
                    .overlay(Color.black.opacity(dimOpacity).animation(.easeInOut(duration: 0.25), value: dimOpacity))
            }
        }
        .overlay { if style == .desktop { DesktopScrim(insets: insets) } }
        .overlay(alignment: .bottom) {
            if wall.refreshing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(.white)
                    Text("正在刷新专辑墙，可能需要 1–3 分钟，请耐心等待…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Capsule().fill(Color.black.opacity(0.62)))
                .padding(.bottom, style == .desktop ? 34 : 24)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: wall.refreshing)
        .ignoresSafeArea()
        // 真正显示封面墙时才加载封面(启动时不再预加载, 播放时也不占这份内存)
        .onAppear { wall.loadIfNeeded() }
    }
}

/// 用 Core Animation 平铺并平移封面层:
/// 每一行是一个含两圈封面的 layer, 只做水平位移动画, 由系统合成器按屏幕刷新率(GPU)插值,
/// 不再用 SwiftUI Canvas 在 CPU 上每帧重画 50 多张图。60Hz / 120Hz / 更高刷新率都能平滑滚动, 几乎不占 CPU。
struct ScrollingCoverWall: NSViewRepresentable {
    let covers: [Cover]
    func makeNSView(context: Context) -> CoverWallNSView { CoverWallNSView() }
    func updateNSView(_ v: CoverWallNSView, context: Context) { v.setCovers(covers) }
}

final class CoverWallNSView: NSView {
    private var covers: [Cover] = []
    private var coversHash = 0
    private var builtSize = CGSize.zero
    private var builtScale: CGFloat = 0
    private var rowLayers: [CALayer] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func setCovers(_ cs: [Cover]) {
        var h = Hasher()
        for c in cs { h.combine(c.id) }
        let hash = h.finalize()
        if hash == coversHash, cs.count == covers.count { return }
        covers = cs
        coversHash = hash
        rebuild()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        rebuild()
    }

    override func layout() {
        super.layout()
        rebuild()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        rebuild()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        rebuild()
    }

    private func rebuild() {
        let size = bounds.size
        let scale = window?.backingScaleFactor ?? 2
        guard let root = layer, window != nil else { return }
        guard size.width > 10, size.height > 10 else { return }
        if size == builtSize, scale == builtScale, !rowLayers.isEmpty { return }
        rowLayers.forEach { $0.removeFromSuperlayer() }
        rowLayers = []
        builtSize = size
        builtScale = scale
        let n = covers.count
        guard n > 0 else { return }
        let cgImages: [CGImage?] = covers.map { $0.image.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        let rows = max(3, Int((size.height / 260).rounded()))
        let tile = size.height / CGFloat(rows)
        let gap = tile * 0.06
        let perRow = max(1, Int(ceil(size.width / tile)) + 2)
        let stride = CoverWallView.coprimeStride(n)
        let loopW = CGFloat(perRow) * tile
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for r in 0..<rows {
            let strip = CALayer()
            strip.anchorPoint = .zero
            strip.bounds = CGRect(x: 0, y: 0, width: loopW * 2, height: tile)
            // 偶数行从 0 向左滚; 奇数行整条先放到 -loopW 再向右滚, 这样任何时刻两侧都有内容,
            // 循环回到起点时图案完全重合, 不会出现"滚完变空再突然跳出来"的情况
            let movingRight = r % 2 == 1
            strip.position = CGPoint(x: movingRight ? -loopW : 0, y: size.height - CGFloat(r + 1) * tile)
            for k in 0..<(perRow * 2) {
                let kk = k % perRow
                // 每行取连续且互不重复的封面(按与总数互质的步长散布), 上下行不重复
                // 且每行第二圈与第一圈完全相同, 保证平移循环无缝衔接
                let idx = ((r * perRow + kk) * stride) % n
                guard let cg = cgImages[idx] else { continue }
                let img = CALayer()
                img.contents = cg
                img.contentsGravity = .resize
                img.contentsScale = scale
                img.frame = CGRect(x: CGFloat(k) * tile + gap / 2, y: gap / 2, width: tile - gap, height: tile - gap)
                strip.addSublayer(img)
            }
            root.addSublayer(strip)
            rowLayers.append(strip)
            let speed = (12.0 + Double(r % 3) * 7.0) * Double(tile / 260.0)
            guard speed > 0 else { continue }
            let anim = CABasicAnimation(keyPath: "transform.translation.x")
            anim.fromValue = 0
            anim.toValue = movingRight ? loopW : -loopW
            anim.duration = Double(loopW) / speed
            anim.repeatCount = .infinity
            anim.timingFunction = CAMediaTimingFunction(name: .linear)
            anim.isRemovedOnCompletion = false
            strip.add(anim, forKey: "scroll")
        }
        CATransaction.commit()
    }
}
