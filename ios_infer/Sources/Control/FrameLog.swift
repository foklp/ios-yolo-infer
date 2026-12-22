import Foundation

/// 帧日志落盘：只做观测，不参与控制计算。
///
/// 每次开始监听开一个 `session-yyyyMMdd-HHmmss.jsonl`，每帧一行 JSON：
/// 输入（检测框 + 参数快照）与输出（CTRL 结果 + 调试量）都记下来，
/// 之后可以用 `FrameReplayer` 离线重放，复现当时每一步为什么这么动。
///
/// 写盘在独立串行队列上，推理线程只做一次 JSON 编码后立刻返回；
/// 单文件超过 32MB 自动分卷（`-part2`、`-part3`…），避免长时间挂机把盘写满。
final class FrameLog {
    static let shared = FrameLog()
    private let queue = DispatchQueue(label: "coresight.framelog", qos: .utility)
    private let fm = FileManager.default
    private let dirName = "coresight-logs"
    private var fileURL: URL?
    private var handle: FileHandle?
    private var fileBytes = 0
    private var buffer = Data()
    private var lastFlush = Date()
    private var sessionStartMs = 0.0
    private var lastSettingsData: Data?
    private var partIndex = 1
    private let flushInterval: TimeInterval = 1.0
    private let flushBytes = 64 * 1024
    private let maxFileBytes = 32 * 1024 * 1024
    private init() {}

    @discardableResult
    func startSession() -> URL? {
        queue.sync {
            self.flushLocked()
            try? self.handle?.close()
            self.handle = nil
            self.buffer.removeAll()
            self.fileBytes = 0
            self.lastSettingsData = nil
            self.partIndex = 1
            self.sessionStartMs = Date().timeIntervalSinceReferenceDate * 1000
            return self.openLocked(name: self.stampName())
        }
    }

    func stopSession() {
        queue.async {
            self.flushLocked()
            try? self.handle?.close()
            self.handle = nil
            self.fileURL = nil
            self.buffer.removeAll()
            self.lastSettingsData = nil
        }
    }

    var currentLogFile: URL? { queue.sync { fileURL } }

    func sessions() -> [URL] {
        let urls = (try? fm.contentsOfDirectory(at: logsDirectory(), includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    func record(seq: UInt32, nowMs: Double, inferMs: UInt32,
                detections: [Detection], result: ControlResult,
                settings: ControlSettings, debug: ControlDebug,
                motion: ViewShift?, measuredMX: Double, measuredMY: Double) {
        let detArray: [[Double]] = detections.map {
            [Double($0.x1), Double($0.y1), Double($0.x2), Double($0.y2), Double($0.score), Double($0.classId)]
        }
        queue.async { [weak self] in
            guard let self, self.handle != nil else { return }
            var obj: [String: Any] = [
                "t": nowMs - self.sessionStartMs,
                "seq": Int(seq),
                "infer": Int(inferMs),
                "det": detArray,
                "out": ["flags": Int(result.flags), "ti": Int(result.targetIndex),
                        "cx": Double(result.cx), "cy": Double(result.cy),
                        "dx": Double(result.dx), "dy": Double(result.dy)],
                "dbg": ["tid": debug.trackId, "vx": debug.vx, "vy": debug.vy,
                        "ex": debug.ex, "ey": debug.ey, "g": debug.gHat, "mu0": debug.mu0,
                        "D": debug.deadtimeFrames, "mx": debug.mx, "my": debug.my,
                        "kp": debug.kpEff, "ux": debug.ux, "uy": debug.uy,
                        "manual": debug.manualActive ? 1 : 0,
                        "mmx": measuredMX.isFinite ? measuredMX : 0,
                        "mmy": measuredMY.isFinite ? measuredMY : 0],
            ]
            // 画面全局运动观测量：测不准的帧不写，避免把 NaN 写进 JSON 里。
            if let motion, motion.dx.isFinite, motion.dy.isFinite, motion.confidence.isFinite {
                obj["mv"] = [motion.dx, motion.dy, motion.confidence]
            }
            // sortedKeys：否则同一组参数每次编码的 key 顺序可能不同，会被误判成"参数变了"。
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(settings), data != self.lastSettingsData {
                self.lastSettingsData = data
                if let cfg = try? JSONSerialization.jsonObject(with: data) { obj["cfg"] = cfg }
            }
            guard let line = try? JSONSerialization.data(withJSONObject: obj) else { return }
            self.buffer.append(line)
            self.buffer.append(0x0A)
            self.fileBytes += line.count + 1
            if self.buffer.count >= self.flushBytes || Date().timeIntervalSince(self.lastFlush) >= self.flushInterval {
                self.flushLocked()
            }
            if self.fileBytes >= self.maxFileBytes { self.rollLocked() }
        }
    }

    private func stampName() -> String {
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyyMMdd-HHmmss"
        return "session-\(df.string(from: Date()))"
    }
    private func logsDirectory() -> URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let dir = docs.appendingPathComponent(dirName, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func openLocked(name: String) -> URL? {
        let url = logsDirectory().appendingPathComponent("\(name).jsonl")
        _ = fm.createFile(atPath: url.path, contents: nil)
        guard let h = try? FileHandle(forWritingTo: url) else { fileURL = nil; return nil }
        handle = h; fileURL = url; fileBytes = 0; lastFlush = Date()
        let header: [String: Any] = ["ev": "start", "v": 1, "t0": sessionStartMs, "part": partIndex]
        if let data = try? JSONSerialization.data(withJSONObject: header) {
            buffer.append(data)
            buffer.append(0x0A)
            fileBytes += data.count + 1
        }
        flushLocked()
        return url
    }

    /// 把缓冲区写进文件；只有持有 `queue` 时才能调用。
    private func flushLocked() {
        guard let handle, !buffer.isEmpty else {
            lastFlush = Date()
            return
        }
        try? handle.write(contentsOf: buffer)
        buffer.removeAll()
        lastFlush = Date()
    }

    /// 分卷：当前文件写满后换 `-partN`，保留同一 session 的时间线。
    private func rollLocked() {
        guard let current = fileURL else { return }
        flushLocked()
        try? handle?.close()
        handle = nil
        partIndex += 1
        let base = current.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "-part\\d+$", with: "", options: .regularExpression)
        _ = openLocked(name: "\(base)-part\(partIndex)")
    }
}
