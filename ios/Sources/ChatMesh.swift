import Network
import UIKit
import WebKit

/// チャット用の接続。対局(Bridge)とは別に、近くでアプリを開いている全員と1台ずつつながる。
/// ここは「つながる・送る・受け取る」だけを受け持つ。中継や履歴は画面側(JavaScript)が行う。
/// アプリが裏でも動いている間(対局の部屋にいる間など)は、裏でもつながったままにする。
final class ChatMesh: NSObject, WKScriptMessageHandler {
    private final class Link {
        let wire: Wire
        let mine: Bool // 自分から呼びかけた接続か
        let since = Date()
        var open = false
        init(_ wire: Wire, mine: Bool) { self.wire = wire; self.mine = mine }
    }

    weak var web: WKWebView?
    /// 裏に回ってもアプリが動き続けるか
    var staysAwake: () -> Bool = { false }
    private let service = "_jantaku-talk._tcp"
    private let maxLinks = 8
    private var uid = ""
    private var running = false
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var found: [String: (endpoint: NWEndpoint, since: Date)] = [:]
    private var links: [String: Link] = [:]
    private var pending: [ObjectIdentifier: Wire] = [:] // 相手がまだ名乗っていない接続
    private var timer: Timer?
    private var lastTick = Date()

    override init() {
        super.init()
        let c = NotificationCenter.default
        c.addObserver(self, selector: #selector(background), name: UIApplication.didEnterBackgroundNotification, object: nil)
        c.addObserver(self, selector: #selector(foreground), name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let m = message.body as? [String: Any], let type = m["t"] as? String else { return }
        if type == "start", let id = m["uid"] as? String, !id.isEmpty, id.utf8.count <= 60 {
            uid = id
            start()
        } else if type == "send", let ids = m["to"] as? [String], let text = m["d"] as? String {
            for id in ids { if let link = links[id], link.open { link.wire.send(text) } }
        }
    }

    // MARK: 開始と停止

    private func start() {
        halt()
        running = true
        lastTick = Date()
        listen()
        browse()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        emit(["t": "reset"])
    }

    private func halt() {
        running = false
        timer?.invalidate(); timer = nil
        endListener(); endBrowser()
        for w in pending.values { w.close() }
        pending = [:]
        for id in Array(links.keys) { close(id) }
        found = [:]
    }

    @objc private func background() { if !staysAwake() { halt() } }
    @objc private func foreground() {
        guard !uid.isEmpty else { return }
        // 裏で止められていたら、つながりは信用できないので最初からやり直す
        if !running || Date().timeIntervalSince(lastTick) > 6 { start() }
    }

    private func tick() {
        lastTick = Date()
        if listener == nil { listen() }
        if browser == nil { browse() }
        connect()
    }

    // MARK: 探す・待つ

    private func endListener() { listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil; listener?.cancel(); listener = nil }
    private func endBrowser() { browser?.stateUpdateHandler = nil; browser?.browseResultsChangedHandler = nil; browser?.cancel(); browser = nil }

    private func listen() {
        endListener()
        guard let l = try? NWListener(using: Wire.parameters()) else { emit(["t": "err"]); return }
        // 端末名の代わりにアプリ内のIDを名乗る。後ろの数字は、開き直したときに新しいほうを選ぶため
        l.service = NWListener.Service(name: "\(uid)-\(Int(Date().timeIntervalSince1970))", type: service)
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self = self, let l = l, l === self.listener else { return }
            if case .failed = state { self.listener = nil } else if case .waiting = state { self.emit(["t": "err"]) }
        }
        listener = l
        l.start(queue: .main)
    }

    private func browse() {
        endBrowser()
        let b = NWBrowser(for: .bonjour(type: service, domain: nil), using: Wire.parameters())
        b.browseResultsChangedHandler = { [weak self, weak b] results, _ in
            guard let self = self, let b = b, b === self.browser else { return }
            var newest: [String: (name: String, endpoint: NWEndpoint)] = [:]
            for r in results {
                guard case let .service(name, _, _, _) = r.endpoint, let cut = name.lastIndex(of: "-") else { continue }
                let id = String(name[..<cut])
                if id == self.uid { continue }
                if let old = newest[id], old.name > name { continue }
                newest[id] = (name, r.endpoint)
            }
            for id in Array(self.found.keys) where newest[id] == nil { self.found[id] = nil }
            for (id, n) in newest { self.found[id] = (n.endpoint, self.found[id]?.since ?? Date()) }
        }
        b.stateUpdateHandler = { [weak self, weak b] state in
            guard let self = self, let b = b, b === self.browser else { return }
            if case .failed = state { self.browser = nil } else if case .waiting = state { self.emit(["t": "err"]) }
        }
        browser = b
        b.start(queue: .main)
    }

    // MARK: 接続

    /// 2台が同時に呼びかけ合わないよう、IDの小さいほうから呼ぶ。
    /// 片方からしか見えていないこともあるので、しばらくつながらなければ大きいほうからも呼ぶ。
    private func connect() {
        for (id, link) in links where !link.open && Date().timeIntervalSince(link.since) > 20 { close(id) }
        for (id, f) in found where links[id] == nil && links.count < maxLinks {
            guard uid < id || Date().timeIntervalSince(f.since) > 8 else { continue }
            let link = Link(Wire(NWConnection(to: f.endpoint, using: Wire.parameters())), mine: true)
            links[id] = link
            // 最初の1通で自分のIDを名乗る
            link.wire.onReady = { [weak self, weak link] in if let self = self, let link = link { link.wire.send(self.uid); self.opened(id, link) } }
            attach(id, link)
            link.wire.start()
        }
    }

    private func accept(_ conn: NWConnection) {
        guard running, pending.count < maxLinks else { conn.cancel(); return }
        let wire = Wire(conn), key = ObjectIdentifier(wire)
        pending[key] = wire
        wire.onEnd = { [weak self] in self?.pending[key] = nil }
        wire.onText = { [weak self, weak wire] id in
            guard let self = self, let wire = wire, self.pending.removeValue(forKey: key) != nil else { return }
            guard !id.isEmpty, id.utf8.count <= 60, id != self.uid else { wire.close(); return }
            if let old = self.links[id] {
                // 呼びかけがすれ違ったら、IDの小さいほうを生かす。つながっていた相手からなら、開き直したとみなす。
                if !old.open && old.mine && self.uid < id { wire.close(); return }
                self.close(id)
            }
            guard self.links.count < self.maxLinks else { wire.close(); return }
            let link = Link(wire, mine: false)
            self.links[id] = link
            self.attach(id, link)
            self.opened(id, link)
        }
        wire.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.pending.removeValue(forKey: key)?.close() }
    }

    private func attach(_ id: String, _ link: Link) {
        link.wire.onText = { [weak self, weak link] text in
            guard let self = self, let link = link, self.links[id] === link else { return }
            self.emit(["t": "data", "id": id, "d": text])
        }
        link.wire.onEnd = { [weak self, weak link] in
            guard let self = self, let link = link, self.links[id] === link else { return }
            self.close(id)
        }
    }

    private func opened(_ id: String, _ link: Link) {
        guard links[id] === link, !link.open else { return }
        link.open = true
        emit(["t": "link", "id": id, "on": true])
    }

    private func close(_ id: String) {
        guard let link = links.removeValue(forKey: id) else { return }
        link.wire.close()
        if link.open { emit(["t": "link", "id": id, "on": false]) }
    }

    private func emit(_ m: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: m), let json = String(data: data, encoding: .utf8) else { return }
        web?.evaluateJavaScript("window.__chat && window.__chat(\(json))", completionHandler: nil)
    }
}
