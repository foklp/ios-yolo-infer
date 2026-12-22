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

    // MARK: 控制参数（改动即持久化并下一帧生效）

    @Published var control: ControlSettings {
        didSet {
            guard !isApplyingControl else { return }
            ControlEngine.shared.update(control)
            let applied = ControlEngine.shared.settings
            if applied != control {
                isApplyingControl = true
                control = applied
                isApplyingControl = false
            }
        }
    }

    /// 最近一帧的控制结果（fmt=5 回包里发出去的内容）。
    @Published private(set) var controlResult: ControlResult?
    /// 跟踪 / 标定调试快照（trackId、速度、误差、gHat）。
    @Published private(set) var controlDebug = ControlDebug()
    @Published private(set) var controlFps: Double = 0
    @Published private(set) var sendFps: Double = 0

    // MARK: 帧日志 / 离线回放

    /// 帧日志开关：默认开，只观测不改控制。
    @Published var frameLogEnabled = true {
        didSet {
            guard oldValue != frameLogEnabled else { return }
            prefs.set(frameLogEnabled, forKey: frameLogKey)
            if frameLogEnabled, isListening {
                _ = FrameLog.shared.startSession()
            } else {
                FrameLog.shared.stopSession()
            }
            refreshFrameLogs()
        }
    }
    /// 已落盘的 session 列表（新的在前）。
    @Published private(set) var frameLogs: [URL] = []
    /// 回放选中的文件。
    @Published var selectedFrameLog: URL?
    /// 回放结论摘要。
    @Published private(set) var replaySummary = ""
    @Published private(set) var isReplaying = false
    private let frameLogKey = "coresight.framelog.enabled"

    /// 帧日志文件名列表（调试卡里的选择器用）。
    func refreshFrameLogs() {
        frameLogs = FrameLog.shared.sessions()
        if let selectedFrameLog, !frameLogs.contains(selectedFrameLog) {
            self.selectedFrameLog = nil
        }
        if selectedFrameLog == nil { selectedFrameLog = frameLogs.first }
    }

    /// 离线回放选中的日志，与实战输出逐帧对比。
    func replaySelectedLog() {
        guard let url = selectedFrameLog, !isReplaying else { return }
        isReplaying = true
        replaySummary = "回放中…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let summary: String
            do {
                summary = try FrameReplayer.replay(url).text
            } catch {
                summary = error.localizedDescription
            }
            DispatchQueue.main.async {
                self?.replaySummary = summary
                self?.isReplaying = false
            }
        }
    }

    // MARK: 模型

    @Published private(set) var modelInfo: ModelInfo?
    @Published private(set) var modelNote = ""
    @Published private(set) var isImportingModel = false
    /// 当前生效的模型输入边长（320 / 416），协议校验与回显都按它来。
    @Published private(set) var inputSize = InputSizeStore.shared.value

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
    private var isApplyingControl = false
    private var receiveStamps: [CFAbsoluteTime] = []
    private var controlStamps: [CFAbsoluteTime] = []
    private var sendStamps: [CFAbsoluteTime] = []
    private var lastInferError = ""
    private var lastInferErrorAt: TimeInterval = 0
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
        control = ControlEngine.shared.settings
        ModelStore.shared.ensureDirectory()
        modelInfo = ModelStore.shared.current()
        frameLogEnabled = defaults.object(forKey: frameLogKey) as? Bool ?? true
        refreshFrameLogs()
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
        modelInfo = ModelStore.shared.current()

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
            loadedCore.onControl = { [weak self] result in
                self?.publishControl(result)
            }
            loadedCore.onInferError = { [weak self] message in
                self?.noteInferError(message)
            }

            DispatchQueue.main.async {
                guard let self else { return }
                self.core = loadedCore
                self.engineName = result.name
                self.engineDetail = result.detail
                self.isBusy = false
                // Core ML 会以模型描述为准，这里把生效边长同步给协议校验与回显。
                self.applyInputSize(result.inputSize, rescaleCrosshair: true)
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

    // MARK: - 输入边长

    /// 切换模型输入边长（320 / 416）。协议校验、解码、张量、后处理、准星都跟着变，
    /// 所以必须重建引擎，这里先停监听再重载。
    func setInputSize(_ size: Int) {
        guard size != inputSize else { return }
        guard !isBusy, !isImportingModel else {
            append("正在忙，稍后再切换输入边长")
            return
        }
        applyInputSize(size, rescaleCrosshair: true)
        append("输入边长切换为 \(size)×\(size)，重载模型并停掉旧监听")
        reloadModel()
    }

    /// 写生效边长；顺带按比例挪准星，避免 320→416 后准星跑到左上角。
    private func applyInputSize(_ size: Int, rescaleCrosshair: Bool) {
        let old = InputSizeStore.shared.value
        guard InputSizeStore.shared.set(size) else {
            inputSize = size
            return
        }
        inputSize = size
        guard rescaleCrosshair, old > 0, old != size else { return }
        let ratio = Double(size) / Double(old)
        isApplyingControl = true
        control.crosshairX = (control.crosshairX * ratio).rounded().clamped(ControlSettings.Limits.crosshair)
        control.crosshairY = (control.crosshairY * ratio).rounded().clamped(ControlSettings.Limits.crosshair)
        isApplyingControl = false
        ControlEngine.shared.update(control)
    }

    // MARK: - 模型管理

    /// 运行中替换模型：先安全停止监听/推理，再重新加载引擎。
    func reloadModel() {
        let wasRunning = wantedRunning
        wantedRunning = false
        stopServer()
        isListening = false
        core = nil
        engineName = "未加载"
        engineDetail = ""
        controlResult = nil
        modelInfo = ModelStore.shared.current()
        statusText = "重载模型…"
        append("重载模型（先停监听，再重建引擎）")
        if wasRunning {
            start()
        } else {
            statusText = modelInfo == nil ? "未导入模型" : "模型已就绪，等待启动"
        }
    }

    func importModel(from url: URL) {
        guard !isImportingModel else { return }
        isImportingModel = true
        modelNote = "正在导入 \(url.lastPathComponent)…"
        append("开始导入模型 \(url.lastPathComponent)")

        // 80MB 的模型复制放后台，避免主线程卡住看起来像"没反应"。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let info = try ModelStore.shared.importModel(from: url)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isImportingModel = false
                    self.modelInfo = info
                    self.modelNote = ""
                    self.append("已导入模型 \(info.fileName) · \(info.sizeText)")
                    self.reloadModel()
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isImportingModel = false
                    self.modelNote = "导入失败: \(error.localizedDescription)"
                    self.append("❌ 导入模型失败: \(error.localizedDescription)")
                }
            }
        }
    }

    func deleteModel() {
        do {
            try ModelStore.shared.deleteCurrent()
            modelInfo = nil
            modelNote = "已删除，导入新模型后才能推理"
            append("已删除当前模型")
            reloadModel()
        } catch {
            modelNote = error.localizedDescription
            append("❌ 删除模型失败: \(error.localizedDescription)")
        }
    }

    /// 清理临时文件：旧模型副本、Documents/tmp、帧日志、导出 JSON、预览与网络缓存。
    /// 当前模型和参数配置都会保留。
    func cleanupTemporaryFiles() {
        guard !isImportingModel else { return }
        // 先关掉正在写的日志，避免删了目录还往里写。
        FrameLog.shared.stopSession()
        let result = ModelStore.shared.cleanupTemporaryFiles()
        previewImage = nil
        previewDetections = []
        modelInfo = ModelStore.shared.current()
        modelNote = result.text
        append("🧹 \(result.text)")
        if frameLogEnabled, isListening {
            _ = FrameLog.shared.startSession()
        }
        refreshFrameLogs()
    }

    // MARK: - 控制参数导入导出

    func exportControlURL() -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("coresight-control.json")
        do {
            try ControlEngine.shared.exportJSON().write(to: url, options: .atomic)
            return url
        } catch {
            append("❌ 导出参数失败: \(error.localizedDescription)")
            return nil
        }
    }

    func importControlJSON(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let applied = try ControlEngine.shared.importJSON(data)
            isApplyingControl = true
            control = applied
            isApplyingControl = false
            append("已导入控制参数 JSON")
        } catch {
            append("❌ 参数导入失败: \(error.localizedDescription)")
        }
    }

    func resetControlDefaults() {
        let applied = ControlEngine.shared.resetToDefaults()
        isApplyingControl = true
        control = applied
        isApplyingControl = false
        append("控制参数已恢复默认")
    }

    /// 手动测试：开一个短窗口，让下一两个回包带上当前算出的位移。
    func manualPulse() {
        ControlEngine.shared.manualPulse()
        append("手动脉冲：已打开 120ms 位移窗口")
    }

    /// 在线增益标定归零（换游戏 / 换灵敏度后用）。
    func resetCalibration() {
        ControlEngine.shared.resetCalibration()
        append("在线标定已重置（gHat = 1.000）")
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
        // 每次开始监听开一份新的帧日志，方便按「一局」回看。
        if frameLogEnabled, let url = FrameLog.shared.startSession() {
            append("帧日志: \(url.lastPathComponent)")
        }
        refreshFrameLogs()
    }

    private func stopServer() {
        FrameLog.shared.stopSession()
        tcp?.stop()
        tcp = nil
        previewImage = nil
        previewDetections = []
        frameWidth = 0
        frameHeight = 0
        receiveStamps.removeAll()
        receiveFps = 0
        controlStamps.removeAll()
        sendStamps.removeAll()
        controlFps = 0
        sendFps = 0
        controlResult = nil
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
            self.lastInferError = ""
        }
    }

    /// 推理报错（多为模型输入边长与设置不一致）：同样的错误 3 秒内只记一条。
    private func noteInferError(_ message: String) {
        let now = Date().timeIntervalSinceReferenceDate
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard message != self.lastInferError || now - self.lastInferErrorAt > 3 else { return }
            self.lastInferError = message
            self.lastInferErrorAt = now
            self.append("⚠️ 推理失败: \(message)")
        }
    }

    private func publishControl(_ result: ControlResult) {
        let now = CFAbsoluteTimeGetCurrent()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.controlResult = result
            self.controlDebug = ControlEngine.shared.debug
            self.controlStamps.append(now)
            if result.hasDisplacement {
                self.sendStamps.append(now)
            }
            if self.controlStamps.count > 600 { self.controlStamps.removeFirst(self.controlStamps.count - 600) }
            if self.sendStamps.count > 600 { self.sendStamps.removeFirst(self.sendStamps.count - 600) }
        }
    }

    private func startFpsTimer() {
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            self.receiveStamps.removeAll { now - $0 > 1.0 }
            self.controlStamps.removeAll { now - $0 > 1.0 }
            self.sendStamps.removeAll { now - $0 > 1.0 }
            self.receiveFps = Double(self.receiveStamps.count)
            self.controlFps = Double(self.controlStamps.count)
            self.sendFps = Double(self.sendStamps.count)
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
