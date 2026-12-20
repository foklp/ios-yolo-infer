import Combine
import Foundation

/// 面板状态 + 服务生命周期。所有 @Published 更新都切回主线程。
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

    @Published var mode: InferMode = .echo {
        didSet { core?.setMode(mode) }
    }

    @Published var transport: TransportMode = .tcp {
        didSet {
            guard transport != oldValue else { return }
            append("切换传输: \(transport.displayName)")
            relaunchServers()
        }
    }

    private var tcp: TCPInferServer?
    private var udp: UDPInferServer?
    private var core: InferCore?
    private var wantedRunning = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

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
            launchServers()
            return
        }

        isBusy = true
        statusText = "加载模型…"
        append("开始加载推理引擎…")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = InferenceSetup.make()
            let loadedCore = InferCore(engine: result.engine)

            DispatchQueue.main.async {
                guard let self else { return }
                self.core = loadedCore
                self.core?.setMode(self.mode)
                self.engineName = result.name
                self.engineDetail = result.detail
                self.isBusy = false
                guard self.wantedRunning else {
                    self.statusText = "已停止"
                    return
                }
                self.append("引擎: \(result.name) · \(result.detail)")
                self.launchServers()
            }
        }
    }

    func stop() {
        wantedRunning = false
        stopServers()
        isListening = false
        statusText = "已停止"
        append("手动停止监听")
    }

    /// 进入后台：释放端口，前台回来再开。
    func suspend() {
        guard wantedRunning else { return }
        stopServers()
        isListening = false
        statusText = "已进入后台，监听暂停"
        append("App 进入后台，socket 已释放（前台亮屏才能收包）")
    }

    func resume() {
        guard wantedRunning, tcp == nil, udp == nil, !isBusy else { return }
        localIPs = LocalIP.addresses()
        launchServers()
    }

    // MARK: - 服务

    private func relaunchServers() {
        guard wantedRunning else { return }
        stopServers()
        launchServers()
    }

    private func launchServers() {
        let core = self.core
        let responder: (InferRequest, String) -> InferResponse = { request, _ in
            core?.respond(request)
                ?? InferResponse(seq: request.seq, tsMs: request.tsMs, inferMs: 0, detections: [])
        }

        switch transport {
        case .tcp:
            let server = TCPInferServer()
            server.events = self
            server.responder = responder
            tcp = server
            server.start()
        case .udpEcho:
            let server = UDPInferServer()
            server.events = self
            server.responder = responder
            udp = server
            server.start()
        }
    }

    private func stopServers() {
        tcp?.stop()
        udp?.stop()
        tcp = nil
        udp = nil
    }

    func resetStats() {
        packetCount = 0
        lastInferMs = 0
        lastReplyMs = 0
        lastCount = 0
        lastPeer = "-"
    }

    // MARK: - 日志

    private func append(_ line: String) {
        let stamp = Self.timeFormatter.string(from: Date())
        var next = logs
        next.insert("[\(stamp)] \(line)", at: 0)
        if next.count > 30 { next.removeLast(next.count - 30) }
        logs = next
    }
}

extension ServerViewModel: InferServerEvents {
    func serverDidStart(port: UInt16) {
        DispatchQueue.main.async {
            self.isListening = true
            self.statusText = "监听中 \(self.transport.displayName) :\(port)"
            self.append("监听已就绪 \(self.transport.displayName) :\(port)")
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
