import Foundation
import Network

/// 1対1の接続。文字のかたまりを、先頭4バイトの長さを付けて送り受けする。すべてメインスレッドで動く。
final class Wire {
    let conn: NWConnection
    var onReady: (() -> Void)?
    var onText: ((String) -> Void)?
    var onEnd: (() -> Void)?
    private var ended = false
    private let maxFrame = 1 << 20

    init(_ conn: NWConnection) { self.conn = conn }

    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 15
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 6
        let p = NWParameters(tls: nil, tcp: tcp)
        p.includePeerToPeer = true
        return p
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self, !self.ended else { return }
            switch state {
            case .ready:
                self.onReady?()
                self.receive()
            case .failed, .cancelled:
                self.finish()
            default:
                break
            }
        }
        conn.start(queue: .main)
    }

    func send(_ text: String) {
        guard !ended else { return }
        let body = Data(text.utf8)
        var size = UInt32(body.count).bigEndian
        var frame = Data(bytes: &size, count: 4)
        frame.append(body)
        conn.send(content: frame, completion: .contentProcessed { [weak self] error in if error != nil { self?.finish() } })
    }

    /// 知らせを出さずに閉じる
    func close() {
        ended = true
        conn.stateUpdateHandler = nil
        conn.cancel()
    }

    private func finish() {
        guard !ended else { return }
        close()
        onEnd?()
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] head, _, _, error in
            guard let self = self, !self.ended else { return }
            guard error == nil, let head = head, head.count == 4 else { self.finish(); return }
            let size = head.reduce(0) { $0 << 8 | Int($1) }
            guard size > 0, size <= self.maxFrame else { self.finish(); return }
            self.conn.receive(minimumIncompleteLength: size, maximumLength: size) { [weak self] body, _, _, error in
                guard let self = self, !self.ended else { return }
                guard error == nil, let body = body, body.count == size, let text = String(data: body, encoding: .utf8) else { self.finish(); return }
                self.onText?(text)
                self.receive()
            }
        }
    }
}
