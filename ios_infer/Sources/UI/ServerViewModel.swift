import Combine
import Foundation
import UIKit

/// 核视 CoreSight 面板状态 + TCP 服务生命周期。所有 @Published 更新都切回主线程。
final class ServerViewModel: ObservableObject {
    @Published private(set) var isListening = false
    @Published private(set) var isBusy = false
    @Published private(set) var engineName = "未加载"
    @Published private(set) var engineDetail = ""
    @Published private(set) var packetCount = 0
    @Published private(set) var lastInferMs: UInt32 = 0
    @Published private(set) var lastReplyMs: Double = 0
    @Published private(set) var lastCount = 0
    @Published private(set) var lastPeer = "-"
    @Published private(set) var localIPs: [String] = []
    @Published private(set) var statusText = "未启动"
    @Published private(set) var logs: [String] = []

    // MARK: 画面回显

    @Published private(set) var previewImage: UIImage?
    @Published private(set) var previewDetections: [Detection] = []
    @Published private(set) var frameWidth = 0
    @Published private(set) var frameHeight = 0
    @Published private(set) var receiveFps: Double = 0

    @Published var showBoxes: Bool {
        didSet {
            guard showBoxes != oldValue else { return }
            prefs.set(showBoxes, forKey: Self.keyShowBoxes)
        }
    }

    @Published var showCrosshair: Bool {
        didSet {
            guard showCrosshair != oldValue else { return }
            prefs.set(showCrosshair, forKey: Self.keyShowCrosshair)
        }
    }

    // MARK: 类目过滤

    @Published private(set) var enabledClasses: Set<Int> = ClassFilterStore.shared.enabledIDs

    var enabledClassSummary: String {
        let names = ClassCatalog.items
            .filter { enabledClasses.contains($0.id) }
            .map { $0.name }
        return names.isEmpty ? "无（已全部过滤）" : names.joined(separator: "、")
    }

    func isClassEnabled(_ id: Int) -> Bool {
        enabledClasses.contains(id)
    }

    func setClassEnabled(_ id: Int, _ on: Bool) {
        guard on != enabledClasses.contains(id) else { return }
        ClassFilterStore.shared.setEnabled(id, on)
        enabledClasses = ClassFilterStore.shared.enabledIDs
        append("类目 \(ClassCatalog.name(id)) \(on ? "开启" : "关闭")")
    }

    private static let keyShowBoxes = "coresight.show_boxes"
    private static let keyShowCrosshair = "coresight.show_crosshair"

    private let prefs = UserDefaults.standard
    private var tcp: TCPInferServer?
    private var core: InferCore?
    private var wantedRunning = false
    private var receiveStamps: [CFAbsoluteTime] = []
    private var fpsTimer: Timer?

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init() {
        let defaults = UserDefaults.standard
        showBoxes = defaults.object(forKey: Self.keyShowBoxes) as? Bool ?? true
        showCrosshair = defaults.object(forKey: Self.keyShowCrosshair) as? Bool ?? true
        startFpsTimer()
    }

    deinit {
        fpsTimer?.invalidate()
    }

    // MARK: - 生命周期

    func start() {
        guard !wantedRunning else { return }
        wantedRunning = true
        localIPs = LocalIP.addresses()

        // 停止/恢复监听不销毁 InferCore：ORT Session 与 Core ML EP 只初始化一次。
        if core != nil {
            isBusy = false
            statusText = "复用常驻推理引擎"
            append("复用常驻引擎，不重新编译模型")
            launchServer()
            return
        }

        isBusy = true
        statusText = "加载模型…"
        append("开始加载推理引擎…")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = InferenceSetup.make()
            let loadedCore = InferCore(engine: result.engine)
            loadedCore.onPreview = { [weak self] pixelBuffer, detections in
                self?.publishPreview(pixelBuffer, detections: detections)
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.core = loadedCore
                self.engineName = result.name
                self.engineDetail = result.detail
                self.isBusy = false
                guard self.wantedRunning else {
                    self.statusText = "已停止"
                    return
                }
                self.append("引擎: \(result.name) · \(result.detail)")
                self.launchServer()
            }
        }
    }

    func stop() {
        wantedRunning = false
        stopServer()
        isListening = false
        statusText = "已停止"
        append("手动停止监听")
    }

    /// 进入后台：释放端口，前台回来再开。
    func suspend() {
        guard wantedRunning else { return }
        stopServer()
        isListening = false
        statusText = "已进入后台，监听暂停"
        append("App 进入后台，socket 已释放（前台亮屏才能收包）")
    }

    func resume() {
        guard wantedRunning, tcp == nil, !isBusy else { return }
        localIPs = LocalIP.addresses()
        launchServer()
    }

    // MARK: - 服务

    private func launchServer() {
        let core = self.core
        let responder: (InferRequest, String) -> InferResponse = { request, _ in
            core?.respond(request)
                ?? InferResponse(seq: request.seq, tsMs: request.tsMs, inferMs: 0, detections: [])
        }

        let server = TCPInferServer()
        server.events = self
        server.responder = responder
        tcp = server
        server.start()
    }

    private func stopServer() {
        tcp?.stop()
        tcp = nil
        previewImage = nil
        previewDetections = []
        frameWidth = 0
        frameHeight = 0
        receiveStamps.removeAll()
        receiveFps = 0
    }

    func resetStats() {
        packetCount = 0
        lastInferMs = 0
        lastReplyMs = 0
        lastCount = 0
        lastPeer = "-"
    }

    // MARK: - 画面回显

    private func publishPreview(_ pixelBuffer: CVPixelBuffer, detections: [Detection]) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard let cg = ImageDecoder.cgImage(from: pixelBuffer) else { return }
        let image = UIImage(cgImage: cg)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.previewImage = image
            self.previewDetections = detections
            self.frameWidth = width
            self.frameHeight = height
        }
    }

    private func startFpsTimer() {
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            self.receiveStamps.removeAll { now - $0 > 1.0 }
            self.receiveFps = Double(self.receiveStamps.count)
        }
        RunLoop.main.add(timer, forMode: .common)
        fpsTimer = timer
    }

    private func noteReceivedFrame() {
        let now = CFAbsoluteTimeGetCurrent()
        receiveStamps.append(now)
        if receiveStamps.count > 240 {
            receiveStamps.removeFirst(receiveStamps.count - 240)
        }
    }

    // MARK: - 日志

    private func append(_ line: String) {
        let stamp = Self.timeFormatter.string(from: Date())
        var next = logs
        next.insert("[\(CoreSightInfo.logTag)] [\(stamp)] \(line)", at: 0)
        if next.count > 30 { next.removeLast(next.count - 30) }
        logs = next
    }
}

extension ServerViewModel: InferServerEvents {
    func serverDidStart(port: UInt16) {
        DispatchQueue.main.async {
            self.isListening = true
            self.statusText = "监听中 TCP :\(port)"
            self.append("TCP 监听已就绪 :\(port)")
        }
    }

    func serverDidStop() {
        DispatchQueue.main.async {
            self.isListening = false
            if self.statusText.hasPrefix("监听中") {
                self.statusText = "已停止"
            }
        }
    }

    func serverDidFail(_ message: String) {
        DispatchQueue.main.async {
            self.isListening = false
            self.statusText = "错误: \(message)"
            self.append("❌ \(message)")
        }
    }

    func serverDidAcceptPeer(_ peer: String) {
        DispatchQueue.main.async {
            self.lastPeer = peer
            self.append("新连接 \(peer)")
        }
    }

    func serverDidReceiveFrame(peer: String, payloadBytes: Int) {
        DispatchQueue.main.async {
            self.packetCount += 1
            self.lastPeer = peer
            self.noteReceivedFrame()
        }
    }

    func serverDidReply(peer: String, replyMs: Double, inferMs: UInt32, count: Int) {
        DispatchQueue.main.async {
            self.lastReplyMs = replyMs
            self.lastInferMs = inferMs
            self.lastCount = count
            self.lastPeer = peer
        }
    }

    func serverDidRejectFrame(peer: String, reason: String) {
        DispatchQueue.main.async {
            self.append("⚠️ \(peer) \(reason)")
        }
    }
}
