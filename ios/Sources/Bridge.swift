import MultipeerConnectivity
import UIKit
import WebKit

/// ゲーム画面(JavaScript)と、iPhone同士の直接通信(Multipeer Connectivity)をつなぐ。
/// 親機は参加者ごとに別のセッションを持ち、参加者は親機とだけ通信する。
final class Bridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private enum Role { case none, host, guest }
    private final class Link {
        let id: String
        let session: MCSession
        var peer: MCPeerID
        var open = false
        init(id: String, session: MCSession, peer: MCPeerID) { self.id = id; self.session = session; self.peer = peer }
    }
    private struct Room { let id: String; let peer: MCPeerID; let name: String; let uid: String }

    weak var web: WKWebView?
    let chat = ChatMesh()
    private let service = "jantaku-mj"
    private var role = Role.none
    private var me = MCPeerID(displayName: "player")
    private var name = "", uid = ""
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    private var rooms: [Room] = []
    private var links: [String: Link] = [:]

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(resumed), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    // MARK: 画面からの指示

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let m = message.body as? [String: Any], let type = m["t"] as? String else { return }
        switch type {
        case "host", "browse":
            stop()
            name = m["name"] as? String ?? ""
            uid = m["uid"] as? String ?? ""
            me = MCPeerID(displayName: Self.short(name))
            role = type == "host" ? .host : .guest
            start()
        case "join":
            if let id = m["id"] as? String { join(id) }
        case "send":
            if let id = m["to"] as? String, let text = m["d"] as? String { send(text, to: id) }
        case "drop":
            if let id = m["id"] as? String { close(id) }
        case "stop":
            stop()
        default:
            break
        }
    }

    private func start() {
        switch role {
        case .host:
            let a = MCNearbyServiceAdvertiser(peer: me, discoveryInfo: ["name": name, "uid": uid], serviceType: service)
            a.delegate = self
            a.startAdvertisingPeer()
            advertiser = a
        case .guest:
            rooms = []
            let b = MCNearbyServiceBrowser(peer: me, serviceType: service)
            b.delegate = self
            b.startBrowsingForPeers()
            browser = b
        case .none:
            break
        }
    }

    private func stopSearching() {
        advertiser?.stopAdvertisingPeer(); advertiser?.delegate = nil; advertiser = nil
        browser?.stopBrowsingForPeers(); browser?.delegate = nil; browser = nil
    }

    private func stop() {
        stopSearching()
        for id in Array(links.keys) { close(id) }
        rooms = []
        role = .none
    }

    private func close(_ id: String) {
        guard let link = links.removeValue(forKey: id) else { return }
        link.session.delegate = nil
        link.session.disconnect()
    }

    private func join(_ id: String) {
        guard let browser = browser, let room = rooms.first(where: { $0.id == id }) else {
            emit(["t": "peer", "id": id, "on": false]); return
        }
        close(id)
        let link = makeLink(id: id, peer: room.peer)
        browser.invitePeer(room.peer, to: link.session, withContext: nil, timeout: 20)
    }

    private func makeLink(id: String, peer: MCPeerID) -> Link {
        let session = MCSession(peer: me, securityIdentity: nil, encryptionPreference: .required)
        session.delegate = self
        let link = Link(id: id, session: session, peer: peer)
        links[id] = link
        return link
    }

    private func send(_ text: String, to id: String) {
        guard let link = links[id], link.open else { return }
        try? link.session.send(Data(text.utf8), toPeers: [link.peer], with: .reliable)
    }

    /// ほかのアプリから戻ったとき、募集や検索が止まっていれば始め直す
    @objc private func resumed() {
        guard role != .none, !(role == .guest && links.values.contains { $0.open }) else { return }
        stopSearching()
        start()
    }

    // MARK: 画面への通知

    private func emit(_ m: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: m), let json = String(data: data, encoding: .utf8) else { return }
        web?.evaluateJavaScript("window.__mj && window.__mj(\(json))", completionHandler: nil)
    }

    private func emitRooms() {
        emit(["t": "rooms", "list": rooms.map { ["id": $0.id, "name": $0.name, "uid": $0.uid] }])
    }

    /// MCPeerIDの名前は1〜63バイト
    private static func short(_ s: String) -> String {
        var t = s.isEmpty ? "player" : s
        while t.utf8.count > 60 { t.removeLast() }
        return t
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        stop()
        webView.reload()
    }
}

// MARK: 親機: 参加の受付

extension Bridge: MCNearbyServiceAdvertiserDelegate {
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        DispatchQueue.main.async {
            guard self.role == .host, self.links.count < 8 else { invitationHandler(false, nil); return }
            let link = self.makeLink(id: UUID().uuidString, peer: peerID)
            invitationHandler(true, link.session)
        }
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async { self.emit(["t": "err"]) }
    }
}

// MARK: 参加者: 部屋を探す

extension Bridge: MCNearbyServiceBrowserDelegate {
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        DispatchQueue.main.async {
            guard browser === self.browser else { return }
            let uid = info?["uid"] ?? ""
            // 親機が開き直したときは古い部屋を消す
            self.rooms.removeAll { $0.peer == peerID || (!uid.isEmpty && $0.uid == uid) }
            self.rooms.append(Room(id: UUID().uuidString, peer: peerID, name: info?["name"] ?? peerID.displayName, uid: uid))
            self.emitRooms()
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        DispatchQueue.main.async {
            guard browser === self.browser else { return }
            self.rooms.removeAll { $0.peer == peerID }
            self.emitRooms()
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async { self.emit(["t": "err"]) }
    }
}

// MARK: 通信

extension Bridge: MCSessionDelegate {
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async {
            guard let link = self.links.values.first(where: { $0.session === session }) else { return }
            switch state {
            case .connected:
                guard !link.open else { return }
                link.peer = peerID
                link.open = true
                if self.role == .guest { self.browser?.stopBrowsingForPeers() }
                self.emit(["t": "peer", "id": link.id, "on": true])
            case .notConnected:
                self.close(link.id)
                self.emit(["t": "peer", "id": link.id, "on": false])
            default:
                break
            }
        }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        guard let text = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            guard let link = self.links.values.first(where: { $0.session === session }) else { return }
            self.emit(["t": "data", "id": link.id, "d": text])
        }
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}
