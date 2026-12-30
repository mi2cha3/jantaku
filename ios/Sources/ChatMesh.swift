import MultipeerConnectivity
import UIKit
import WebKit

/// チャット用の接続。対局(Bridge)とは別に、近くでアプリを開いている全員と1台ずつつながる。
/// ここは「つながる・送る・受け取る」だけを受け持つ。中継や履歴は画面側(JavaScript)が行う。
final class ChatMesh: NSObject, WKScriptMessageHandler {
    private final class Link {
        let uid: String
        let session: MCSession
        let mine: Bool // 自分から呼びかけた接続か
        let since = Date()
        var peer: MCPeerID
        var open = false
        init(uid: String, session: MCSession, peer: MCPeerID, mine: Bool) { self.uid = uid; self.session = session; self.peer = peer; self.mine = mine }
    }

    weak var web: WKWebView?
    private let service = "jantaku-chat"
    private let maxLinks = 8
    private var uid = ""
    private var running = false
    private var me = MCPeerID(displayName: "player")
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    private var found: [String: (peer: MCPeerID, since: Date)] = [:]
    private var links: [String: Link] = [:]
    private var timer: Timer?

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
            let data = Data(text.utf8)
            for id in ids {
                guard let link = links[id], link.open else { continue }
                try? link.session.send(data, toPeers: [link.peer], with: .reliable)
            }
        }
    }

    // MARK: 開始と停止

    private func start() {
        halt()
        running = true
        // 相手を見分けられるよう、端末名の代わりにアプリ内のIDを名乗る
        me = MCPeerID(displayName: uid)
        let a = MCNearbyServiceAdvertiser(peer: me, discoveryInfo: nil, serviceType: service)
        a.delegate = self
        a.startAdvertisingPeer()
        advertiser = a
        let b = MCNearbyServiceBrowser(peer: me, serviceType: service)
        b.delegate = self
        b.startBrowsingForPeers()
        browser = b
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.connect() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        emit(["t": "reset"])
    }

    private func halt() {
        running = false
        timer?.invalidate(); timer = nil
        advertiser?.stopAdvertisingPeer(); advertiser?.delegate = nil; advertiser = nil
        browser?.stopBrowsingForPeers(); browser?.delegate = nil; browser = nil
        for id in Array(links.keys) { close(id) }
        found = [:]
    }

    @objc private func background() { halt() }
    @objc private func foreground() { if !uid.isEmpty && !running { start() } }

    // MARK: 接続

    /// 2台が同時に呼びかけ合わないよう、IDの小さいほうから呼ぶ。
    /// 片方からしか見えていないこともあるので、しばらくつながらなければ大きいほうからも呼ぶ。
    private func connect() {
        for link in Array(links.values) where !link.open && Date().timeIntervalSince(link.since) > 20 { close(link.uid) }
        guard let browser = browser else { return }
        for (id, f) in found where links[id] == nil && links.count < maxLinks {
            guard uid < id || Date().timeIntervalSince(f.since) > 8 else { continue }
            let link = makeLink(id, peer: f.peer, mine: true)
            browser.invitePeer(f.peer, to: link.session, withContext: nil, timeout: 15)
        }
    }

    private func makeLink(_ id: String, peer: MCPeerID, mine: Bool) -> Link {
        let session = MCSession(peer: me, securityIdentity: nil, encryptionPreference: .required)
        session.delegate = self
        let link = Link(uid: id, session: session, peer: peer, mine: mine)
        links[id] = link
        return link
    }

    private func close(_ id: String) {
        guard let link = links.removeValue(forKey: id) else { return }
        link.session.delegate = nil
        link.session.disconnect()
        if link.open { emit(["t": "link", "id": id, "on": false]) }
    }

    private func opened(_ link: Link, _ peer: MCPeerID) {
        guard !link.open else { return }
        link.peer = peer
        link.open = true
        emit(["t": "link", "id": link.uid, "on": true])
    }

    private func emit(_ m: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: m), let json = String(data: data, encoding: .utf8) else { return }
        web?.evaluateJavaScript("window.__chat && window.__chat(\(json))", completionHandler: nil)
    }
}

extension ChatMesh: MCNearbyServiceAdvertiserDelegate {
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        DispatchQueue.main.async {
            let id = peerID.displayName
            guard advertiser === self.advertiser, id != self.uid else { invitationHandler(false, nil); return }
            if let old = self.links[id] {
                // 呼びかけがすれ違ったら、IDの小さいほうを生かす。つながっていた相手からなら、開き直したとみなす。
                if !old.open && old.mine && self.uid < id { invitationHandler(false, nil); return }
                self.close(id)
            }
            guard self.links.count < self.maxLinks else { invitationHandler(false, nil); return }
            invitationHandler(true, self.makeLink(id, peer: peerID, mine: false).session)
        }
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async { self.emit(["t": "err"]) }
    }
}

extension ChatMesh: MCNearbyServiceBrowserDelegate {
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        DispatchQueue.main.async {
            guard browser === self.browser, peerID.displayName != self.uid else { return }
            self.found[peerID.displayName] = (peerID, Date())
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        DispatchQueue.main.async {
            guard browser === self.browser, self.found[peerID.displayName]?.peer == peerID else { return }
            self.found[peerID.displayName] = nil
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async { self.emit(["t": "err"]) }
    }
}

extension ChatMesh: MCSessionDelegate {
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async {
            guard let link = self.links.values.first(where: { $0.session === session }) else { return }
            switch state {
            case .connected:
                self.opened(link, peerID)
            case .notConnected:
                self.close(link.uid)
            default:
                break
            }
        }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        guard let text = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            guard let link = self.links.values.first(where: { $0.session === session }) else { return }
            self.opened(link, peerID) // 接続の知らせより先にデータが届くことがある
            self.emit(["t": "data", "id": link.uid, "d": text])
        }
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}
