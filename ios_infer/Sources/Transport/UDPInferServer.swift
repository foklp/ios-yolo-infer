import Foundation
import Network

/// UDP 9000：一个数据报 = 一条协议消息体（无长度前缀）。
/// 只用来做连通性/延迟测试；正式传 320 图请用 TCP，避免 IP 分片丢包。
final class UDPInferServer {
    weak var events: InferServerEvents?
    var responder: ((InferRequest, String) -> InferResponse)?

    /// 单个数据报安全上限，超过就不建议走 UDP。
    static let safeDatagramSize = 1400

    private let port: NWEndpoint.Port
    private let queue = DispatchQueue(label: "yolo.server.udp")
    private let inferQueue = DispatchQueue(label: "yolo.server.udp.infer", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()

    private var listener: NWListener?
    private var links: [String: NWConnection] = [:]
    private var started = false

    init(port: UInt16 = ServerPort.value) {
        self.port = NWEndpoint.Port(rawValue: port) ?? 9000
        queue.setSpecific(key: queueKey, value: ())
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            do {
                let params = NWParameters.udp
                params.allowLocalEndpointReuse = true

                let listener = try NWListener(using: params, on: self.port)
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    self.queue.async {
                        switch state {
                        case .ready:
                            self.events?.serverDidStart(port: self.port.rawValue)
                        case .failed(let error):
                            self.events?.serverDidFail("UDP 监听失败: \(error.localizedDescription)")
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
                self.events?.serverDidFail("UDP 端口 \(self.port.rawValue) 不可用: \(error.localizedDescription)")
            }
        }
    }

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
        for (_, connection) in links { connection.cancel() }
        links.removeAll()
        started = false
    }

    private func accept(_ connection: NWConnection) {
        let peer = EndpointUtil.describe(connection.endpoint)
        links[peer] = connection
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.queue.async { self?.links[peer] = nil }
                connection.cancel()
            }
        }
        connection.start(queue: queue)
        events?.serverDidAcceptPeer(peer)
        receive(on: connection, peer: peer)
    }

    private func receive(on connection: NWConnection, peer: String) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.handle(datagram: data, peer: peer, connection: connection)
            }
            if error == nil {
                self.receive(on: connection, peer: peer)
            } else {
                connection.cancel()
            }
        }
    }

    private func handle(datagram: Data, peer: String, connection: NWConnection) {
        var bytes = [UInt8](datagram)
        // 兼容客户端仍然加了 4 字节长度前缀的情况
        if bytes.count > 4,
           Array(bytes[0..<4]) != Proto.requestMagic {
            let length = (Int(bytes[0]) << 24) | (Int(bytes[1]) << 16) | (Int(bytes[2]) << 8) | Int(bytes[3])
            if length == bytes.count - 4 {
                bytes.removeFirst(4)
            }
        }

        guard let request = InferRequest.decode(bytes) else {
            events?.serverDidRejectFrame(peer: peer, reason: "UDP 数据报解析失败（\(bytes.count) 字节）")
            return
        }
        events?.serverDidReceiveFrame(peer: peer, payloadBytes: request.payload.count)

        let receiveTime = DispatchTime.now()
        let responder = self.responder
        inferQueue.async { [weak self] in
            let response = responder?(request, peer)
                ?? InferResponse(seq: request.seq, tsMs: request.tsMs, inferMs: 0, detections: [])
            let payload = response.encoded()
            connection.send(content: payload, completion: .contentProcessed { error in
                guard let self else { return }
                let ms = TimeUtil.msSince(receiveTime)
                self.queue.async {
                    if let error {
                        self.events?.serverDidFail("UDP 回包失败: \(error.localizedDescription)")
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
