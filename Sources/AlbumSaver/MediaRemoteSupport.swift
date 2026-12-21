import Foundation
import Darwin

/// 通过系统 perl 进程读取 MediaRemote 正在播放信息(macOS 15.4 起第三方进程直接读取会被拒绝)。
/// 详见 Sources/MediaRemoteHelper/mrhelper.m
struct RemoteNowPlaying {
    var hasInfo = false
    var playing = false
    var title = ""
    var artist = ""
    var album = ""
    var duration: Double = 0
    var elapsedTime: Double = 0
    var playbackRate: Double = 0
    var trackIdentifier = ""
    var artworkData: Data?
}

final class MediaRemoteHelper: @unchecked Sendable {
    static let shared = MediaRemoteHelper()

    private let lock = NSLock()
    private var process: Process?
    private var inPipe: Pipe?
    private var outPipe: Pipe?
    private var writeFD: Int32 = -1
    private var readFD: Int32 = -1
    private var lineBuffer: [UInt8] = []
    private var unavailableLogged = false

    private init() {}

    private func resourceURL(_ name: String) -> URL? {
        var dirs: [URL] = []
        if let r = Bundle.main.resourceURL { dirs.append(r) }
        dirs.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources"))
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        dirs.append(exe)
        dirs.append(exe.deletingLastPathComponent().appendingPathComponent("Resources"))
        for d in dirs {
            let u = d.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    private func ensureStartedLocked() -> Bool {
        if let p = process, p.isRunning, writeFD >= 0, readFD >= 0 { return true }
        stopLocked()
        guard let lib = resourceURL("libMRRead.bundle"), let script = resourceURL("mrhelper.pl") else {
            if !unavailableLogged {
                unavailableLogged = true
                NSLog("AS media helper resources missing")
            }
            return false
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = [script.path, lib.path]
        let input = Pipe()
        let output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            NSLog("AS media helper launch failed: \(error)")
            return false
        }
        process = p
        inPipe = input
        outPipe = output
        writeFD = input.fileHandleForWriting.fileDescriptor
        readFD = output.fileHandleForReading.fileDescriptor
        lineBuffer.removeAll(keepingCapacity: true)
        return true
    }

    private func stopLocked() {
        if let p = process {
            if p.isRunning { p.terminate() }
        }
        try? inPipe?.fileHandleForWriting.close()
        try? outPipe?.fileHandleForReading.close()
        process = nil
        inPipe = nil
        outPipe = nil
        writeFD = -1
        readFD = -1
        lineBuffer.removeAll(keepingCapacity: false)
    }

    private func readLineLocked(timeout: TimeInterval) -> Data? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let idx = lineBuffer.firstIndex(of: 0x0A) {
                let line = Data(lineBuffer[..<idx])
                lineBuffer.removeFirst(idx + 1)
                return line
            }
            let remain = deadline.timeIntervalSinceNow
            if remain <= 0 { return nil }
            var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let ms = Int32(max(1, min(remain * 1000.0, 200)))
            let r = poll(&pfd, 1, ms)
            if r > 0 {
                if (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                    var tmp = [UInt8](repeating: 0, count: 65536)
                    let n = tmp.withUnsafeMutableBytes { buf -> Int in
                        guard let base = buf.baseAddress else { return -1 }
                        return read(readFD, base, buf.count)
                    }
                    if n > 0 {
                        lineBuffer.append(contentsOf: tmp[0..<n])
                    } else if n == 0 {
                        return nil
                    } else if errno != EINTR {
                        return nil
                    }
                }
            } else if r < 0 && errno != EINTR {
                return nil
            }
        }
    }

    /// 提前拉起 perl helper 并等它完成加载, 避免第一次查询卡在冷启动
    func warmUp() {
        lock.lock()
        defer { lock.unlock() }
        guard ensureStartedLocked() else { return }
        do { try inPipe?.fileHandleForWriting.write(contentsOf: Data("ping\n".utf8)) } catch { stopLocked(); return }
        _ = readLineLocked(timeout: 3.0)
    }

    /// 同步查询(调用方在后台队列); 返回 nil 表示 helper 不可用/超时
    func query(bundleID: String, includeArtwork: Bool, timeout: TimeInterval? = nil) -> RemoteNowPlaying? {
        guard !bundleID.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard ensureStartedLocked() else { return nil }
        let command = "\(includeArtwork ? "art" : "info") \(bundleID)\n"
        do {
            try inPipe?.fileHandleForWriting.write(contentsOf: Data(command.utf8))
        } catch {
            stopLocked()
            return nil
        }
        let limit = timeout ?? (includeArtwork ? 2.2 : 1.5)
        guard let line = readLineLocked(timeout: limit) else {
            stopLocked()
            return nil
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        var r = RemoteNowPlaying()
        r.hasInfo = (obj["hasInfo"] as? Bool) ?? false
        r.playing = (obj["playing"] as? Bool) ?? false
        r.title = ((obj["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        r.artist = ((obj["artist"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        r.album = ((obj["album"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        r.duration = max(0, (obj["duration"] as? Double) ?? 0)
        r.elapsedTime = max(0, (obj["elapsedTime"] as? Double) ?? 0)
        r.playbackRate = (obj["playbackRate"] as? Double) ?? 0
        r.trackIdentifier = (obj["trackIdentifier"] as? String) ?? ""
        if let b64 = obj["artworkData"] as? String, !b64.isEmpty {
            r.artworkData = Data(base64Encoded: b64)
        }
        return r
    }

    /// 系统当前选中的「正在播放」应用 PID; 返回 -1 表示未知/超时/helper 不可用。
    /// macOS 15.4+ 会把第三方的 MediaRemote 控制命令转交给这个应用, 因此发送前要确认它是不是目标音乐平台。
    func nowPlayingPID(timeout: TimeInterval = 1.0) -> pid_t {
        lock.lock()
        defer { lock.unlock() }
        guard ensureStartedLocked() else { return -1 }
        do {
            try inPipe?.fileHandleForWriting.write(contentsOf: Data("now\n".utf8))
        } catch {
            stopLocked()
            return -1
        }
        guard let line = readLineLocked(timeout: timeout) else {
            stopLocked()
            return -1
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let pid = obj["pid"] as? Int else { return -1 }
        return pid_t(pid)
    }

    func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
    }
}
