import Foundation
import Network

/// 核视 CoreSight 的 TCP 9000 服务端：4 字节大端长度前缀 + 协议消息体。
/// 320x320 JPEG(80) 通常 25~45KB，单包超过 MTU 会触发 IP 分片，
/// 弱网/热点下丢一片整包就废；TCP 流式读取 + 长度前缀最稳。
final class TCPInferServer {
    weak var events: InferServerEvents?
    /// 收到完整一帧后的处理逻辑，返回响应。
    var responder: ((InferRequest, String) -> InferResponse)?

    private let port: NWEndpoint.Port
    private let queue = DispatchQueue(label: "coresight.server.tcp")
    private let inferQueue = DispatchQueue(label: "coresight.server.tcp.infer", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()

    private var listener: NWListener?
    private var clients: [UUID: TCPClientLink] = [:]
    private var started = false

    init(port: UInt16 = ServerPort.value) {
        self.port = NWEndpoint.Port(rawValue: port) ?? 9000
        queue.setSpecific(key: queueKey, value: ())
    }

    var localPort: UInt16 { port.rawValue }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            do {
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true

                let listener = try NWListener(using: params, on: self.port)
                listener.service = NWListener.Service(name: "CoreSight", type: "_yolo320._tcp")
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    self.queue.async {
                        switch state {
                        case .ready:
                            self.events?.serverDidStart(port: self.port.rawValue)
                        case .failed(let error):
                            self.events?.serverDidFail("TCP 监听失败: \(error.localizedDescription)")
                            self.stopInternal()
                        case .cancelled:
                            self.events?.serverDidStop()
                        default:
                            break
                        }
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    self.queue.async { self.accept(connection) }
                }
                self.listener = listener
                self.started = true
                listener.start(queue: self.queue)
            } catch {
                self.events?.serverDidFail("TCP 端口 \(self.port.rawValue) 不可用: \(error.localizedDescription)")
            }
        }
    }

    /// 同步停止：保证重新绑定 9000 之前端口已经释放。
    func stop() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopInternal()
        } else {
            queue.sync { stopInternal() }
        }
    }

    private func stopInternal() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        for (_, link) in clients { link.close() }
        clients.removeAll()
        started = false
    }

    // MARK: - 连接

    private func accept(_ connection: NWConnection) {
        let id = UUID()
        let peer = EndpointUtil.describe(connection.endpoint)
        let link = TCPClientLink(id: id, connection: connection, peer: peer, queue: queue)

        link.onFrame = { [weak self] body, t0 in
            self?.handle(body: body, peer: peer, receiveTime: t0, connection: connection)
        }
        link.onClose = { [weak self] in
            self?.queue.async {
                self?.clients[id] = nil
            }
        }

        clients[id] = link
        events?.serverDidAcceptPeer(peer)
        link.start()
    }

    private func handle(body: [UInt8], peer: String, receiveTime: DispatchTime, connection: NWConnection) {
        guard let request = InferRequest.decode(body) else {
            let expected = InputSizeStore.shared.value
            events?.serverDidRejectFrame(
                peer: peer,
                reason: "协议解析失败（\(body.count) 字节，当前期望 \(expected)×\(expected) 帧）"
            )
            return
        }
        events?.serverDidReceiveFrame(peer: peer, payloadBytes: request.payload.count)

        let responder = self.responder
        inferQueue.async { [weak self] in
            let response = responder?(request, peer)
                ?? InferResponse(seq: request.seq, tsMs: request.tsMs, inferMs: 0, detections: [])
            let payload = response.encoded()

            var frame = Data(capacity: 4 + payload.count)
            var length = UInt32(payload.count).bigEndian
            Swift.withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
            frame.append(payload)

            connection.send(content: frame, completion: .contentProcessed { error in
                guard let self else { return }
                let ms = TimeUtil.msSince(receiveTime)
                self.queue.async {
                    if let error {
                        self.events?.serverDidFail("TCP 回包失败: \(error.localizedDescription)")
                        return
                    }
                    self.events?.serverDidReply(
                        peer: peer,
                        replyMs: ms,
                        inferMs: response.inferMs,
                        count: response.detections.count
                    )
                }
            })
        }
    }
}

/// 单个 TCP 连接：累积字节流 -> 按长度前缀切帧。
private final class TCPClientLink {
    let id: UUID
    let connection: NWConnection
    let peer: String

    var onFrame: (([UInt8], DispatchTime) -> Void)?
    var onClose: (() -> Void)?

    private let queue: DispatchQueue
    private var buffer: [UInt8] = []
    private var closed = false

    init(id: UUID, connection: NWConnection, peer: String, queue: DispatchQueue) {
        self.id = id
        self.connection = connection
        self.peer = peer
        self.queue = queue
        buffer.reserveCapacity(70_000)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.readNext()
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func close() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClose?()
    }

    private func readNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 512 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.buffer.append(contentsOf: data)
                self.drain()
            }
            if error != nil {
                self.close()
                return
            }
            if isComplete {
                self.close()
                return
            }
            self.readNext()
        }
    }

    private func drain() {
        while !closed {
            guard buffer.count >= 4 else { return }
            let length = (Int(buffer[0]) << 24)
                | (Int(buffer[1]) << 16)
                | (Int(buffer[2]) << 8)
                | Int(buffer[3])
            if length <= 0 || length > Proto.maxPayload {
                close()
                return
            }
            guard buffer.count >= 4 + length else { return }

            let body = Array(buffer[4..<(4 + length)])
            buffer.removeFirst(4 + length)
            onFrame?(body, DispatchTime.now())
        }
    }
}
