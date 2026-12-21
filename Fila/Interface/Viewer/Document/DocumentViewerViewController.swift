import FilaBackendUI
import FilaFormats
import FilaLog
import FilaProtocol
import SnapKit
import Then
import UIKit
import WebKit

final class DocumentViewerViewController: TabContentViewController, WKNavigationDelegate {
    private let handler: DocumentSchemeHandler?
    private let policy: DocumentPreviewPolicy
    private let file: DescriptorFile
    private var webView: WKWebView?
    private var rules: WKContentRuleList?
    private var retried = false

    private let status = StatusView(content: .loading(String(localized: "Opening…")))
    private var state = State.loading
    private var documentNavigation: WKNavigation?

    private enum State { case loading, shown, abandoned }

    init(details: FileDetails, file: DescriptorFile, policy: DocumentPreviewPolicy = .office) {
        self.policy = policy
        self.file = file
        let name = (details.path as NSString).lastPathComponent
        let mime = policy == .office ? FileFormat.documentMIMEType(name: name) : "text/html"
        handler = mime.map {
            DocumentSchemeHandler(file: file, name: name, mimeType: $0, contentSecurityPolicy: policy.contentSecurityPolicy)
        }
        super.init(nibName: nil, bundle: nil)
        title = name
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.addSubview(status)
        status.snp.makeConstraints { $0.edges.equalToSuperview() }

        guard let handler else { return abandon("no document type for its name") }
        if policy != .office {
            let action = UIAction(
                title: String(localized: "Allow Scripts and HTTPS for This Preview"),
                state: policy == .interactiveHTML ? .on : .off,
            ) { [weak self] _ in
                guard let self else { return }
                viewerContainer?.setHTMLPolicy(
                    policy == .offlineHTML ? .interactiveHTML : .offlineHTML,
                    file: file,
                    from: self,
                )
            }
            viewerContainer?.childMenuElements = [action]
        }
        DocumentContentRules.load(policy) { [weak self] rules in
            guard let self, state == .loading else { return }
            guard let rules else {
                abandon("the content rules did not compile", readHTML: policy != .office)
                return
            }
            self.rules = rules
            loadDocument(handler, rules: rules)
        }
    }

    private func loadDocument(_ handler: DocumentSchemeHandler, rules: WKContentRuleList) {
        let web = WKWebView(frame: .zero, configuration: WKWebViewConfiguration().then {
            $0.websiteDataStore = .nonPersistent()
            $0.defaultWebpagePreferences.allowsContentJavaScript = policy.allowsScripts
            $0.preferences.javaScriptCanOpenWindowsAutomatically = false
            $0.mediaTypesRequiringUserActionForPlayback = .all
            $0.setURLSchemeHandler(handler, forURLScheme: DocumentSchemeHandler.scheme)
            $0.userContentController.add(rules)
        }).then {
            $0.allowsLinkPreview = false
            $0.navigationDelegate = self
        }
        webView = web
        state = .loading
        status.isHidden = false
        view.insertSubview(web, belowSubview: status)
        web.snp.makeConstraints { $0.edges.equalTo(view.safeAreaLayoutGuide) }
        documentNavigation = web.load(URLRequest(url: handler.url))
    }

    private func retireWebView() {
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        documentNavigation = nil
    }

    override func willMove(toParent parent: UIViewController?) {
        super.willMove(toParent: parent)
        if parent == nil, isViewLoaded {
            state = .abandoned
            retireWebView()
        }
    }

    private func abandon(_ reason: String, readHTML: Bool = false) {
        guard state != .abandoned else { return }
        state = .abandoned
        FilaLog.info("document viewer: \(reason)")
        retireWebView()
        DispatchQueue.main.async { [weak self] in
            guard let self, let container = viewerContainer else { return }
            if readHTML {
                container.showStaticHTML(file: file, from: self)
            } else {
                container.documentViewerFailed(from: self)
            }
        }
    }

    func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard web === webView, let handler, let url = action.request.url else { return decisionHandler(.cancel) }
        if policy != .office {
            decisionHandler(action.targetFrame?.isMainFrame == true && handler.isDocument(url) ? .allow : .cancel)
            return
        }
        if handler.isDocument(url) { return decisionHandler(.allow) }
        if action.navigationType == .linkActivated {
            decisionHandler(.cancel)
            if ["http", "https", "mailto"].contains(url.scheme?.lowercased()) { UIApplication.shared.open(url) }
            return
        }
        let isSubframe = action.targetFrame.map { !$0.isMainFrame } ?? false
        let isConverted = ["x-apple-ql-id", "about"].contains(url.scheme?.lowercased())
        decisionHandler(isSubframe && isConverted ? .allow : .cancel)
    }

    func webView(_ web: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard web === webView else { return decisionHandler(.cancel) }
        guard response.canShowMIMEType else {
            decisionHandler(.cancel)
            if response.isForMainFrame { abandon("WebKit cannot show \(response.response.mimeType ?? "its type")") }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, state == .loading, let navigation, navigation === documentNavigation else { return }
        state = .shown
        status.isHidden = true
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(webView, navigation, error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(webView, navigation, error)
    }

    private func failed(_ web: WKWebView, _ navigation: WKNavigation?, _ error: Error) {
        guard web === webView, state == .loading, let navigation, navigation === documentNavigation else { return }
        let failure = error as NSError
        if failure.domain == WKError.errorDomain, failure.code == WKError.webContentProcessTerminated.rawValue {
            webViewWebContentProcessDidTerminate(web)
        } else {
            abandon("the document failed to load: \(error)")
        }
    }

    func webViewWebContentProcessDidTerminate(_ web: WKWebView) {
        guard web === webView, state != .abandoned, let handler, let rules else { return }
        let phase = state == .shown ? "after display" : "before display"
        switch policy.afterProcessExit(hadDisplayed: state == .shown, alreadyRetried: retried) {
        case .retry:
            FilaLog.info("document viewer: WebContent ended \(phase); retrying \(policy.rawValue) once")
            retried = true
            retireWebView()
            DispatchQueue.main.async { [weak self] in
                guard let self, state != .abandoned else { return }
                loadDocument(handler, rules: rules)
            }
        case .readStaticHTML:
            abandon("WebContent ended \(phase); switching to static HTML text", readHTML: true)
        case .reportFailure:
            abandon("WebContent ended \(phase)")
        }
    }
}

@MainActor
private enum DocumentContentRules {
    private static var compiled: [DocumentPreviewPolicy: WKContentRuleList] = [:]
    private static var waiting: [DocumentPreviewPolicy: [(WKContentRuleList?) -> Void]] = [:]

    static func load(_ policy: DocumentPreviewPolicy, _ completion: @escaping (WKContentRuleList?) -> Void) {
        if let list = compiled[policy] { completion(list); return }
        guard let store = WKContentRuleListStore.default() else { completion(nil); return }
        waiting[policy, default: []].append(completion)
        guard waiting[policy]?.count == 1 else { return }
        store.compileContentRuleList(
            forIdentifier: "wiki.qaq.fila.preview." + policy.rawValue,
            encodedContentRuleList: policy.contentRules(documentScheme: DocumentSchemeHandler.scheme),
        ) { list, error in
            if let error { FilaLog.warning("document content rules: \(error)") }
            compiled[policy] = list
            for caller in waiting.removeValue(forKey: policy) ?? [] { caller(list) }
        }
    }
}
