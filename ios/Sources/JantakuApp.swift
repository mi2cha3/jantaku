import SwiftUI
import WebKit

@main
struct JantakuApp: App {
    var body: some Scene {
        WindowGroup {
            GameView()
                .ignoresSafeArea()
                .statusBar(hidden: true)
                .background(Color(red: 0.043, green: 0.231, blue: 0.212).ignoresSafeArea())
        }
    }
}

/// ゲーム本体(index.html)を表示する
struct GameView: UIViewRepresentable {
    func makeCoordinator() -> Bridge { Bridge() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "mj")
        config.userContentController.add(context.coordinator.chat, name: "chat")
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let view = GameWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.scrollView.bounces = false
        view.navigationDelegate = context.coordinator
        context.coordinator.web = view
        context.coordinator.chat.web = view

        // 対局中に画面が消えると接続が切れるため、開いている間は消灯しない
        UIApplication.shared.isIdleTimerDisabled = true

        if let page = Bundle.main.url(forResource: "index", withExtension: "html") {
            view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}
}

/// 切り欠き(ダイナミックアイランド)の幅を、変わるたびにページへ知らせる
final class GameWebView: WKWebView {
    private var sent = ""

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        tellInsets()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        tellInsets()
    }

    func tellInsets(force: Bool = false) {
        guard let i = window?.safeAreaInsets, bounds.width > 0 else { return }
        let args = [i.top, i.right, i.bottom, i.left, bounds.width, bounds.height]
            .map { String(Double($0)) }.joined(separator: ",")
        if args == sent && !force { return }
        sent = args
        evaluateJavaScript("window.__inset && window.__inset(\(args))", completionHandler: nil)
    }
}
