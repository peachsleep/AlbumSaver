import SwiftUI
import AppKit

@MainActor
final class WallModel: ObservableObject {
    @Published var covers: [Cover] = []
    @Published var loading = false
    private let lib = CoverLibrary()
    private var loadTask: Task<Void, Never>?
    private var loadGeneration = 0

    func loadIfNeeded() {
        guard covers.isEmpty, !loading else { return }
        reload()
    }

    func reload() {
        guard !loading else { return }
        loading = true
        loadGeneration += 1
        let gen = loadGeneration
        loadTask?.cancel()
        NSLog("AS wall reload begin")
        loadTask = Task { [weak self] in
            guard let self else { return }
            // 先立即显示磁盘里已有的缩略图, 再在后台补齐; 未打开封面墙时不触发任何加载
            let quick = await lib.loadQuick(limit: 48)
            if Task.isCancelled || self.loadGeneration != gen { return }
            if !quick.isEmpty { self.covers = quick }
            let cs = await lib.load()
            if Task.isCancelled || self.loadGeneration != gen { return }
            self.covers = cs
            NSLog("AS wall loaded \(cs.count) covers; by source: \(Dictionary(grouping: cs, by: \.source).mapValues(\.count))")
            self.loading = false
            self.loadTask = nil
        }
    }

    /// 取消正在进行的封面加载/下载(例如退出 App 时)
    func cancelLoading() {
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        loading = false
    }

    func importImages(_ urls: [URL]) {
        Task {
            _ = await lib.importImages(urls)
            self.cancelLoading()
            self.reload()
        }
    }
}

struct CoverWallView: View {
    @ObservedObject var wall: WallModel
    var style: ViewStyle = .window
    var insets = EdgeInsets()
    @State private var start = Date()
    static func coprimeStride(_ n: Int) -> Int {
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        var s = 5
        while gcd(s, max(n, 1)) != 1 { s += 1 }
        return s
    }
    var body: some View {
        GeometryReader { geo in
            let rows = max(3, Int((geo.size.height / 260).rounded()))
            let tile = geo.size.height / CGFloat(rows)
            let gap = tile * 0.06
            ZStack {
                Color.black
                if wall.covers.isEmpty {
                    Text(wall.loading ? "正在加载封面…" : "没有可用封面").foregroundStyle(.white.opacity(0.5))
                } else {
                    let cs = wall.covers
                    let stride = Self.coprimeStride(cs.count)
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { tl in
                        let t = tl.date.timeIntervalSince(start)
                        Canvas { ctx, size in
                            let perRow = Int(ceil(size.width / tile)) + 2
                            for r in 0..<rows {
                                let speed = (12.0 + Double(r % 3) * 7) * (r % 2 == 0 ? 1 : -1) * Double(tile / 260)
                                let loopW = CGFloat(perRow) * tile
                                var off = CGFloat(t * speed).truncatingRemainder(dividingBy: loopW)
                                if off < 0 { off += loopW }
                                for k in 0..<perRow {
                                    let x = CGFloat(k) * tile - off
                                    let xw = x < -tile ? x + loopW : x
                                    let idx = ((r * 7 + k) * stride + r * 3) % cs.count
                                    guard let sym = ctx.resolveSymbol(id: idx) else { continue }
                                    ctx.draw(sym, in: CGRect(x: xw + gap / 2, y: CGFloat(r) * tile + gap / 2,
                                                             width: tile - gap, height: tile - gap))
                                }
                            }
                        } symbols: {
                            ForEach(Array(cs.enumerated()), id: \.offset) { i, c in
                                Image(nsImage: c.image).resizable().frame(width: 240, height: 240).tag(i)
                            }
                        }
                    }
                    .overlay(Color.black.opacity(style == .desktop ? 0.5 : 0.18))
                }
            }
        }
        .overlay { if style == .desktop { DesktopScrim(insets: insets) } }
        .ignoresSafeArea()
        // 真正显示封面墙时才加载封面(启动时不再预加载, 播放时也不占这份内存)
        .onAppear { wall.loadIfNeeded() }
    }
}
