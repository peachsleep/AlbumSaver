import Foundation
import AppKit
import SwiftUI

/// 专辑墙的封面来源；设置页可拖动/上下调整优先级
enum WallSource: String, CaseIterable, Identifiable, Codable, Sendable {
    case uploads
    case appleRecent
    case appleLibrary
    case qqMusic
    case neteaseMusic
    case charts

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .uploads: return "我导入的图片"
        case .appleRecent: return "Apple Music 最近播放"
        case .appleLibrary: return "Apple Music 资料库"
        case .qqMusic: return "QQ音乐 歌单与最近播放"
        case .neteaseMusic: return "网易云音乐 歌单与最近播放"
        case .charts: return "榜单补足（Apple / QQ / 网易云）"
        }
    }

    var platform: MusicPlatform? {
        switch self {
        case .appleRecent, .appleLibrary: return .appleMusic
        case .qqMusic: return .qqMusic
        case .neteaseMusic: return .netease
        default: return nil
        }
    }
}

/// 专辑墙来源顺序设置，保存在 UserDefaults
final class WallSettings: ObservableObject {
    static let shared = WallSettings()
    static let defaultsKey = "wallSourceOrderV1"
    static let defaultOrder: [WallSource] = [.uploads, .appleRecent, .appleLibrary, .qqMusic, .neteaseMusic, .charts]

    @Published var order: [WallSource] {
        didSet { save() }
    }

    private init() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.defaultsKey) ?? []
        var list = saved.compactMap { WallSource(rawValue: $0) }
        for s in WallSource.allCases where !list.contains(s) { list.append(s) }
        order = list.isEmpty ? Self.defaultOrder : list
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

    func shift(_ source: WallSource, by delta: Int) {
        guard let i = order.firstIndex(of: source) else { return }
        let j = i + delta
        guard order.indices.contains(j) else { return }
        var next = order
        next.swapAt(i, j)
        order = next
    }

    /// 当前正在运行的音乐平台 App
    static func runningPlatforms() -> Set<MusicPlatform> {
        var out = Set<MusicPlatform>()
        let apps = NSWorkspace.shared.runningApplications
        for p in MusicPlatform.allCases where apps.contains(where: { $0.bundleIdentifier == p.bundleID }) {
            out.insert(p)
        }
        return out
    }

    /// 哪些来源因"当前只有一个平台在线且正在播放"而被提升(可给予更多封面配额)
    static func boostedSources(activePlatform: MusicPlatform?, running: Set<MusicPlatform>) -> Set<WallSource> {
        // 只有"仅一个平台在线, 且它正是当前活跃平台"时才提升; 若活跃平台已经退出(activePlatform 还停留在旧值),
        // 不能把已退出的平台提到前面, 应按默认排序展示剩下的在线平台/默认来源
        guard running.count <= 1, let active = activePlatform, running.contains(active) else { return [] }
        switch active {
        case .appleMusic: return [.appleRecent, .appleLibrary]
        case .qqMusic: return [.qqMusic]
        case .netease: return [.neteaseMusic]
        case .spotify: return []
        }
    }

    /// 有效排序：
    /// - 多个音乐平台同时在线：严格按设置里的顺序（默认排序为准）
    /// - 只有一个音乐平台在线且正在播放：把该平台的封面来源提到最前，让专辑墙随播放平台调整
    static func effectiveOrder(base: [WallSource], activePlatform: MusicPlatform?, running: Set<MusicPlatform>) -> [WallSource] {
        let boost = boostedSources(activePlatform: activePlatform, running: running)
        guard !boost.isEmpty else { return base }
        let boosted = base.filter { boost.contains($0) }
        return boosted + base.filter { !boost.contains($0) }
    }
}
