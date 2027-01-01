import SwiftUI
import WebKit

/// "Signed in as **********": the account name stays hidden until a click on the stars, and a click on the name hides
/// it again, so a screenshot shows no name by accident. Always the same number of stars: they tell nothing about the name.
struct SignedInName: View {
    var name: String
    @State private var shown = false

    var body: some View {
        HStack(spacing: 4) {
            Text("Signed in as").fixedSize()
            Button { shown.toggle() } label: {
                // verbatim: in plain Text, asterisks are Markdown.
                Text(verbatim: shown ? name : "**********")
                    .lineLimit(1).truncationMode(.tail).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(shown ? "Click to hide the account name" : "Click to show the account name")
            .accessibilityLabel(shown ? name : "Account name hidden")
            .accessibilityHint(shown ? "Hides the account name" : "Shows the account name")
        }
        .onDisappear { shown = false }
        // SwiftUI can keep a closed window's state: hidden again at the next opening.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in shown = false }
    }
}

/// The store's own sign-in page in a web view. MGT Launcher only takes the one-time authorization code
/// from the final redirect and hands it to gogdl (GOG), Legendary (Epic) or nile (Amazon); it never sees the password.
struct SignInSheet: View {
    var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    @State private var failed = false
    /// A new value loads a fresh sign-in page; a page hands over its code only once.
    @State private var attempt = 0
    /// Amazon's sign-in page comes from nile (it carries this Mac's device data), so it is fetched first.
    @State private var amazonURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                StoreIcon(store: store)
                Text("Sign in to \(store.title)").font(.headline).foregroundStyle(Theme.text)
                Spacer()
                if working { ProgressView().controlSize(.small) }
            }
            if store == .xbox {
                // Xodus opens Microsoft's own sign-in window (a separate window) and keeps the sign-in itself.
                VStack(spacing: 12) {
                    if working { ProgressView() }
                    Text(working ? "Finish signing in in Microsoft's sign-in window. It can open behind this one."
                         : "Xbox sign-in happens in Microsoft's own window, opened by Xodus.")
                        .font(.callout).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
                    if !working {
                        Button("Open Microsoft Sign-In") { startXbox() }.buttonStyle(EmberButtonStyle())
                    }
                    Text("Xbox support uses Xodus, an unofficial client: Microsoft does not support it.")
                        .font(.caption).foregroundStyle(Theme.warning).multilineTextAlignment(.center)
                }
                .frame(width: 520, height: 220)
            } else if store == .amazon && amazonURL == nil {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(failed ? "Amazon's sign-in page could not be prepared." : "Preparing Amazon's sign-in page…")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                }
                .frame(width: 680, height: 560)
                .task(id: attempt) { startAmazon() }
            } else {
            StoreSignInWeb(store: store, amazonURL: amazonURL) { code in
                working = true
                let finish: (Bool) -> Void = { ok in
                    working = false
                    if ok {
                        dismiss()
                        Launcher.shared.signedIn(store)
                    } else { failed = true }
                }
                switch store {
                case .gog: Stores.shared.gogSignIn(code: code, completion: finish)
                case .epic: Stores.shared.epicSignIn(code: code, completion: finish)
                case .amazon: Stores.shared.amazonSignIn(code: code, completion: finish)
                case .xbox: finish(false)
                }
            }
            .id(attempt)
            .frame(width: 680, height: 560)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Text(failed ? "Sign-in did not finish. Try again." :
                        "Tokens are kept in Application Support/MGT Launcher, readable only by you, and never logged.")
                    .font(.caption)
                    .foregroundStyle(failed ? Theme.error : Theme.textSecondary)
                Spacer()
                if failed {
                    Button("Try Again") {
                        failed = false
                        amazonURL = nil
                        attempt += 1
                    }
                }
                Button("Cancel") {
                    if store == .xbox { XboxSupport.shared.cancelSignIn() }
                    Launcher.shared.signInCancelled(store)
                    dismiss()
                }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .background(Theme.background)
        // Closed any other way (Esc, the window going away): Microsoft's window must not stay open on its own.
        .onDisappear { if store == .xbox && working { XboxSupport.shared.cancelSignIn() } }
    }

    private func startXbox() {
        working = true
        failed = false
        XboxSupport.shared.signIn { ok in
            working = false
            if ok {
                dismiss()
                Launcher.shared.signedIn(store)
            } else { failed = true }
        }
    }

    private func startAmazon() {
        Stores.shared.amazonStartLogin { login in
            if let login, let url = URL(string: login.url) { amazonURL = url } else { failed = true }
        }
    }
}

private struct StoreSignInWeb: NSViewRepresentable {
    var store: Store
    var amazonURL: URL?
    var onCode: (String) -> Void

    static let gogURL = "https://auth.gog.com/auth?client_id=46899977096215655&redirect_uri=https%3A%2F%2Fembed.gog.com%2Fon_login_success%3Forigin%3Dclient&response_type=code&layout=client2"
    // Epic's login, redirecting to the page that shows the authorization code for Legendary's client.
    static let epicURL = "https://www.epicgames.com/id/login?redirectUrl=https%3A%2F%2Fwww.epicgames.com%2Fid%2Fapi%2Fredirect%3FclientId%3D34a02cf8f4414e29b15921876da36f9a%26responseType%3Dcode"

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = context.coordinator
        web.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        let url: URL? = switch store {
        case .gog: URL(string: Self.gogURL)
        case .epic: URL(string: Self.epicURL)
        case .amazon: amazonURL
        case .xbox: nil
        }
        if let url { web.load(URLRequest(url: url)) }
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(store: store, onCode: onCode) }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let store: Store
        let onCode: (String) -> Void
        var delivered = false

        init(store: Store, onCode: @escaping (String) -> Void) {
            self.store = store
            self.onCode = onCode
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            if store == .gog, deliverGOG(navigationAction.request.url) {
                decisionHandler(.cancel)
                return
            }
            if store == .amazon, deliverAmazon(navigationAction.request.url) {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            switch store {
            case .xbox:
                return
            case .amazon:
                _ = deliverAmazon(webView.url)
            case .gog:
                _ = deliverGOG(webView.url)
            case .epic:
                guard !delivered, let url = webView.url, url.host?.hasSuffix("epicgames.com") == true,
                      url.path.contains("/id/api/redirect") else { return }
                webView.evaluateJavaScript("document.body.innerText") { [weak self] result, _ in
                    guard let self, !self.delivered, let text = result as? String,
                          let data = text.data(using: .utf8),
                          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let code = object["authorizationCode"] as? String, !code.isEmpty else { return }
                    self.delivered = true
                    self.onCode(code)
                }
            }
        }

        /// Amazon's last redirect carries the code as openid.oa2.authorization_code.
        private func deliverAmazon(_ url: URL?) -> Bool {
            guard !delivered, let url,
                  let code = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "openid.oa2.authorization_code" })?.value, !code.isEmpty else { return false }
            delivered = true
            onCode(code)
            return true
        }

        private func deliverGOG(_ url: URL?) -> Bool {
            guard !delivered, let url, url.host?.hasSuffix("gog.com") == true,
                  url.path.contains("on_login_success"),
                  let code = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "code" })?.value, !code.isEmpty else { return false }
            delivered = true
            onCode(code)
            return true
        }
    }
}
