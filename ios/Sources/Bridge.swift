import AVFoundation
import Network
import UIKit
import UserNotifications
import WebKit

/// ゲーム画面(JavaScript)と、iPhone同士の直接通信(Network.framework のピアツーピア)をつなぐ。
/// Multipeer Connectivity はアプリが裏に回ると必ず切断するため、自前の接続を使い、
/// 部屋にいる間だけ無音の再生でアプリを動かし続ける。
final class Bridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private enum Role { case none, host, guest }
    private final class Link {
        let id: String
        let conn: NWConnection
        var open = false
        init(id: String, conn: NWConnection) { self.id = id; self.conn = conn }
    }
    private struct Room { let id: String; let endpoint: NWEndpoint; let name: String; let uid: String }

    weak var web: WKWebView?
    let chat = ChatMesh()
    private let service = "_jantaku-p2p._tcp"
    private let maxFrame = 1 << 20
    private var role = Role.none
    private var name = "", uid = ""
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var rooms: [Room] = []
    private var links: [String: Link] = [:]
    private var chatAlways = false
    private let awake = StayAwake()
    private var ticker: Timer?
    private var lastTick = Date()

    override init() {
        super.init()
        chat.staysAwake = { [weak self] in self.map { $0.role != .none || $0.chatAlways } ?? false }
        let c = NotificationCenter.default
        c.addObserver(self, selector: #selector(resumed), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    // MARK: 画面からの指示

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let m = message.body as? [String: Any], let type = m["t"] as? String else { return }
        switch type {
        case "host", "browse":
            stop()
            name = m["name"] as? String ?? ""
            uid = m["uid"] as? String ?? ""
            role = type == "host" ? .host : .guest
            start()
        case "join":
            if let id = m["id"] as? String { join(id) }
        case "send":
            if let id = m["to"] as? String, let text = m["d"] as? String { send(text, to: id) }
        case "drop":
            if let id = m["id"] as? String { close(id) }
        case "turn":
            if let text = m["m"] as? String { notify("turn", "雀卓", text) }
        case "note":
            if let title = m["title"] as? String, let text = m["m"] as? String { notify("chat", title, text) }
        case "awake":
            // 部屋にいなくても、閉じている間のチャットを受け取る
            chatAlways = m["on"] as? Bool ?? false
            if chatAlways { askNotification() }
            keepAwake()
        case "stop":
            stop()
        default:
            break
        }
    }

    private func start() {
        askNotification()
        keepAwake()
        if role == .host { listen() } else if role == .guest { browse() }
    }

    private func keepAwake() {
        guard role != .none || chatAlways else {
            ticker?.invalidate(); ticker = nil
            awake.stop()
            return
        }
        awake.start()
        guard ticker == nil else { return }
        lastTick = Date()
        // 裏にいる間もゲーム画面の時計を進める
        ticker = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.lastTick = Date()
            if UIApplication.shared.applicationState == .background {
                self.web?.evaluateJavaScript("window.__bg = Date.now(); 1", completionHandler: nil)
            }
        }
    }

    private func stopSearching() {
        listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil; listener?.cancel(); listener = nil
        browser?.stateUpdateHandler = nil; browser?.browseResultsChangedHandler = nil; browser?.cancel(); browser = nil
    }

    private func stop() {
        stopSearching()
        for id in Array(links.keys) { close(id) }
        rooms = []
        role = .none
        keepAwake()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    /// 裏で止められていた場合は、募集や検索をやり直す
    @objc private func resumed() {
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        guard role != .none || chatAlways else { return }
        awake.start()
        if Date().timeIntervalSince(lastTick) > 4 {
            if role == .host { listen() } else if role == .guest && !links.values.contains(where: { $0.open }) { browse() }
        }
        lastTick = Date()
    }

    // MARK: 接続

    private static func parameters() -> NWParameters {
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

    private func listen() {
        stopSearching()
        guard let l = try? NWListener(using: Self.parameters()) else { emit(["t": "err"]); return }
        // 後ろの数字が大きいほど新しい募集。開き直したとき、参加者側は新しいほうを選ぶ
        let stamp = String(Int(Date().timeIntervalSince1970))
        l.service = NWListener.Service(name: "\(uid)-\(stamp)", type: service, domain: nil, txtRecord: NWTXTRecord(["name": name, "uid": uid]))
        l.newConnectionHandler = { [weak self] conn in
            guard let self = self, self.role == .host, self.links.count < 12 else { conn.cancel(); return }
            self.open(Link(id: UUID().uuidString, conn: conn))
        }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self = self, let l = l, l === self.listener else { return }
            if case .failed = state {
                self.listener = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if self.role == .host && self.listener == nil { self.listen() } }
            } else if case .waiting = state {
                self.emit(["t": "err"])
            }
        }
        listener = l
        l.start(queue: .main)
    }

    private func browse() {
        stopSearching()
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: service, domain: nil), using: Self.parameters())
        b.browseResultsChangedHandler = { [weak self, weak b] results, _ in
            guard let self = self, let b = b, b === self.browser else { return }
            var newest: [String: Room] = [:]
            for r in results {
                guard case let .service(serviceName, _, _, _) = r.endpoint, case let .bonjour(txt) = r.metadata else { continue }
                let uid = txt["uid"] ?? serviceName
                if let old = newest[uid], old.id > serviceName { continue }
                newest[uid] = Room(id: serviceName, endpoint: r.endpoint, name: txt["name"] ?? "友達", uid: uid)
            }
            self.rooms = newest.values.sorted { $0.name < $1.name }
            self.emit(["t": "rooms", "list": self.rooms.map { ["id": $0.id, "name": $0.name, "uid": $0.uid] }])
        }
        b.stateUpdateHandler = { [weak self, weak b] state in
            guard let self = self, let b = b, b === self.browser else { return }
            if case .failed = state {
                self.browser = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if self.role == .guest && self.browser == nil && self.links.isEmpty { self.browse() } }
            } else if case .waiting = state {
                self.emit(["t": "err"])
            }
        }
        browser = b
        b.start(queue: .main)
    }

    private func join(_ id: String) {
        guard let room = rooms.first(where: { $0.id == id }) else { emit(["t": "peer", "id": id, "on": false]); return }
        close(id)
        let link = Link(id: id, conn: NWConnection(to: room.endpoint, using: Self.parameters()))
        open(link)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self, weak link] in
            if let self = self, let link = link, !link.open { self.lost(link) }
        }
    }

    private func open(_ link: Link) {
        links[link.id] = link
        link.conn.stateUpdateHandler = { [weak self, weak link] state in
            guard let self = self, let link = link, self.links[link.id] === link else { return }
            switch state {
            case .ready:
                guard !link.open else { return }
                link.open = true
                if self.role == .guest { self.browser?.cancel(); self.browser = nil }
                self.emit(["t": "peer", "id": link.id, "on": true])
                self.receive(link)
            case .failed, .cancelled:
                self.lost(link)
            default:
                break
            }
        }
        link.conn.start(queue: .main)
    }

    private func close(_ id: String) {
        guard let link = links.removeValue(forKey: id) else { return }
        link.conn.stateUpdateHandler = nil
        // 直前に送った「閉じます」が届くよう、少し待ってから切る
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { link.conn.cancel() }
    }

    private func lost(_ link: Link) {
        guard links[link.id] === link else { return }
        close(link.id)
        emit(["t": "peer", "id": link.id, "on": false])
    }

    // 1通ごとに、先頭の4バイトで長さを伝える

    private func send(_ text: String, to id: String) {
        guard let link = links[id], link.open else { return }
        let body = Data(text.utf8)
        var size = UInt32(body.count).bigEndian
        var frame = Data(bytes: &size, count: 4)
        frame.append(body)
        link.conn.send(content: frame, completion: .contentProcessed { [weak self, weak link] error in
            if error != nil, let self = self, let link = link { self.lost(link) }
        })
    }

    private func receive(_ link: Link) {
        link.conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self, weak link] head, _, _, error in
            guard let self = self, let link = link, self.links[link.id] === link else { return }
            guard error == nil, let head = head, head.count == 4 else { self.lost(link); return }
            let size = head.reduce(0) { $0 << 8 | Int($1) }
            guard size > 0, size <= self.maxFrame else { self.lost(link); return }
            link.conn.receive(minimumIncompleteLength: size, maximumLength: size) { [weak self, weak link] body, _, _, error in
                guard let self = self, let link = link, self.links[link.id] === link else { return }
                guard error == nil, let body = body, body.count == size, let text = String(data: body, encoding: .utf8) else { self.lost(link); return }
                self.emit(["t": "data", "id": link.id, "d": text])
                self.receive(link)
            }
        }
    }

    // MARK: 通知

    private func askNotification() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notify(_ id: String, _ title: String, _ text: String) {
        guard UIApplication.shared.applicationState != .active else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = text
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
    }

    // MARK: 画面への知らせ

    private func emit(_ m: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: m), let json = String(data: data, encoding: .utf8) else { return }
        web?.evaluateJavaScript("window.__mj && window.__mj(\(json))", completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        (webView as? GameWebView)?.tellInsets(force: true)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        stop()
        webView.reload()
    }
}

/// 無音を流し続けて、裏に回ってもアプリが止められないようにする。ほかのアプリの音楽は止めない。
final class StayAwake: NSObject {
    private var player: AVAudioPlayer?
    private var wanted = false

    override init() {
        super.init()
        let c = NotificationCenter.default
        c.addObserver(self, selector: #selector(interrupted), name: AVAudioSession.interruptionNotification, object: nil)
        c.addObserver(self, selector: #selector(restart), name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    }

    func start() {
        wanted = true
        if player?.isPlaying == true { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
        if player == nil {
            player = try? AVAudioPlayer(data: Self.silence())
            player?.numberOfLoops = -1
        }
        player?.play()
    }

    func stop() {
        wanted = false
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    @objc private func interrupted(_ n: Notification) {
        guard wanted, let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
        DispatchQueue.main.async { if self.wanted { self.start() } }
    }

    @objc private func restart() {
        DispatchQueue.main.async { self.player = nil; if self.wanted { self.start() } }
    }

    /// 1秒ぶんの無音のWAV(8kHz・16bit・モノラル)
    private static func silence() -> Data {
        let rate: UInt32 = 8000, bytes: UInt32 = rate * 2
        var d = Data()
        func put(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func put16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); put(36 + bytes); d.append(contentsOf: Array("WAVEfmt ".utf8)); put(16)
        put16(1); put16(1); put(rate); put(rate * 2); put16(2); put16(16)
        d.append(contentsOf: Array("data".utf8)); put(bytes)
        d.append(Data(count: Int(bytes)))
        return d
    }
}
