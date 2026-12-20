import Foundation
import Network

/// 服务端事件回调。TCP 实现在自己的串行队列里触发，调用方需自行切回主线程。
protocol InferServerEvents: AnyObject {
    func serverDidStart(port: UInt16)
    func serverDidStop()
    func serverDidFail(_ message: String)
    func serverDidAcceptPeer(_ peer: String)
    func serverDidReceiveFrame(peer: String, payloadBytes: Int)
    func serverDidReply(peer: String, replyMs: Double, inferMs: UInt32, count: Int)
    func serverDidRejectFrame(peer: String, reason: String)
}

/// 核视 CoreSight 的 TCP 监听端口。
enum ServerPort {
    static let value: UInt16 = 9000
}

enum EndpointUtil {
    static func describe(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, let port):
            return "\(host):\(port.rawValue)"
        default:
            return "\(endpoint)"
        }
    }
}

enum TimeUtil {
    static func msSince(_ t0: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- t0.uptimeNanoseconds) / 1_000_000.0
    }
}
