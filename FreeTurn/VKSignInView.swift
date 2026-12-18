import SwiftUI
import WebKit

/// A user-operated VK ID login. No automatic solving, password entry or access
/// to the user's normal browser session. Only the explicit button shares credentials.
struct VKSignInView: View {
    @StateObject private var model = VKSignInModel()
    @Environment(\.dismiss) private var dismiss
    var useSession: (VKSessionInput) -> Void

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Text("Sign in on the official VK page. FreeTurn keeps only the VK session needed to connect.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .padding()
                if let error = model.error {
                    Text(error).font(.footnote).foregroundColor(.red).padding(.horizontal)
                }
                VKSignInWebView(view: model.webView)
                Button {
                    model.finish { session in
                        dismiss()
                        useSession(session)
                    }
                } label: {
                    if model.reading {
                        ProgressView().frame(maxWidth: .infinity)
                    } else {
                        Text("Use this account and connect").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.reading)
                .padding()
            }
            .navigationTitle("VK sign-in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Reload") { model.begin() }.disabled(model.reading)
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear { model.beginIfNeeded() }
        .onDisappear { model.close() }
    }
}

private struct VKSignInWebView: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

@MainActor
private final class VKSignInModel: NSObject, ObservableObject, WKNavigationDelegate {
    private static let loginPage = URL(string: "https://id.vk.ru/account/")!
    private let store = WKWebsiteDataStore.nonPersistent()
    private var requestID = UUID()
    private var open = true

    @Published private(set) var error: String?
    @Published private(set) var reading = false

    private(set) lazy var webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        return view
    }()

    func beginIfNeeded() {
        if webView.url == nil { begin() }
    }

    func begin() {
        error = nil
        webView.load(URLRequest(url: Self.loginPage))
    }

    func close() {
        open = false
        requestID = UUID()
        webView.stopLoading()
    }

    func finish(_ onSuccess: @escaping (VKSessionInput) -> Void) {
        guard !reading, open, let url = webView.url,
              VKSessionInput.signInPageAllowed(url) else {
            error = "Wait for the VK sign-in page to load."
            return
        }
        reading = true
        error = nil
        let id = UUID()
        requestID = id
        // The real WebKit UA, not an Android/desktop disguise.
        webView.evaluateJavaScript("navigator.userAgent") { [weak self] value, _ in
            guard let self, self.open, self.requestID == id else { return }
            let agent = value as? String ?? ""
            self.store.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, self.open, self.requestID == id else { return }
                self.reading = false
                guard let session = VKSessionInput.fromWebCookies(cookies, userAgent: agent) else {
                    self.error = "No signed-in VK session found. Finish signing in, then try again."
                    return
                }
                onSuccess(session)
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, VKSessionInput.signInPageAllowed(url) else {
            decisionHandler(.cancel)
            return
        }
        if action.targetFrame == nil {
            decisionHandler(.cancel)
            webView.load(action.request)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard let url = response.response.url, VKSessionInput.signInPageAllowed(url) else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        self.error = "Could not load VK sign-in. Check the connection and tap Reload."
    }
}
