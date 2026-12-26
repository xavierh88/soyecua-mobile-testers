import UIKit
import WebKit
import CoreLocation
import Network
import SafariServices
import UserNotifications

final class ViewController: UIViewController,
                            WKNavigationDelegate,
                            WKUIDelegate,
                            WKScriptMessageHandler,
                            CLLocationManagerDelegate {

    private static let homeURL = URL(string: "https://soyecua.com/")!
    private static let nativeMessageName = "soyecuaNative"

    private let initialURL: URL?
    private var webView: WKWebView!
    private let progressView = UIProgressView(progressViewStyle: .bar)
    private let refreshControl = UIRefreshControl()
    private let offlineView = UIView()
    private let locationManager = CLLocationManager()
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.soyecua.network.monitor")
    private var progressObservation: NSKeyValueObservation?
    private var isOffline = false

    init(initialURL: URL? = nil) {
        self.initialURL = initialURL
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        self.initialURL = nil
        super.init(coder: coder)
    }

    deinit {
        progressObservation?.invalidate()
        pathMonitor.cancel()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: Self.nativeMessageName)
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        return .darkContent
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white

        setupLocationManager()
        setupWebView()
        setupProgressBar()
        setupOfflineOverlay()
        startNetworkMonitoring()

        let startURL = sanitizedSoyEcuaURL(initialURL) ?? Self.homeURL
        webView.load(URLRequest(url: startURL))
    }

    func openSoyEcuaURL(_ url: URL) {
        guard let target = sanitizedSoyEcuaURL(url) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.offlineView.isHidden = true
            self?.webView?.load(URLRequest(url: target))
        }
    }

    private func sanitizedSoyEcuaURL(_ url: URL?) -> URL? {
        guard let url = url,
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              isSoyEcuaHost(url.host) else {
            return nil
        }
        return url
    }

    private func isSoyEcuaHost(_ host: String?) -> Bool {
        guard let h = host?.lowercased() else { return false }
        return h == "soyecua.com" || h == "www.soyecua.com"
    }

    // MARK: - Setup

    private func setupLocationManager() {
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    private func setupWebView() {
        let contentController = WKUserContentController()
        contentController.add(self, name: Self.nativeMessageName)

        // Inject native platform marker before page scripts run so UI enables native Share/Haptics
        // and hides Android-only APK download links (Apple App Store Guideline 2.3.10 compliance)
        let bridgeScript = """
        window.__SOYECUA_IOS_NATIVE__ = {
          platform: 'ios',
          version: '1.0.3',
          build: 4,
          native: true
        };
        """
        let userScript = WKUserScript(source: bridgeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        contentController.addUserScript(userScript)

        let config = WKWebViewConfiguration()
        config.userContentController = contentController
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.applicationNameForUserAgent = "SoyEcuA-iOS/1.0.3"

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.translatesAutoresizingMaskIntoConstraints = false
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.backgroundColor = UIColor(red: 245/255, green: 248/255, blue: 1.0, alpha: 1.0)
        wv.isOpaque = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.scrollView.bounces = true

        // Native iOS Pull-to-Refresh
        refreshControl.tintColor = UIColor(red: 1/255, green: 63/255, blue: 233/255, alpha: 1.0)
        refreshControl.addTarget(self, action: #selector(handlePullToRefresh), for: .valueChanged)
        wv.scrollView.refreshControl = refreshControl

        view.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            wv.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            wv.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        ])

        self.webView = wv

        progressObservation = wv.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
            guard let self = self else { return }
            let progress = Float(webView.estimatedProgress)
            DispatchQueue.main.async {
                self.progressView.isHidden = progress >= 1.0
                self.progressView.setProgress(progress >= 1.0 ? 0.0 : progress, animated: progress < 1.0)
            }
        }
    }

    private func setupProgressBar() {
        progressView.translatesAutoresizingMaskIntoConstraints = false
        progressView.progressTintColor = UIColor(red: 1/255, green: 63/255, blue: 233/255, alpha: 1.0)
        progressView.trackTintColor = .clear
        progressView.isHidden = true
        view.addSubview(progressView)
        NSLayoutConstraint.activate([
            progressView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            progressView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progressView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            progressView.heightAnchor.constraint(equalToConstant: 3)
        ])
    }

    private func setupOfflineOverlay() {
        offlineView.translatesAutoresizingMaskIntoConstraints = false
        offlineView.backgroundColor = UIColor(red: 245/255, green: 248/255, blue: 1.0, alpha: 1.0)
        offlineView.isHidden = true

        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12

        let badge = UILabel()
        badge.text = "SoyEcuA · El barrio vivo"
        badge.font = .systemFont(ofSize: 14, weight: .bold)
        badge.textColor = UIColor(red: 1/255, green: 63/255, blue: 233/255, alpha: 1.0)

        let title = UILabel()
        title.text = "Sin conexión a internet"
        title.font = .systemFont(ofSize: 22, weight: .bold)
        title.textColor = UIColor(red: 9/255, green: 18/255, blue: 51/255, alpha: 1.0)
        title.textAlignment = .center

        let desc = UILabel()
        desc.text = "Verifica tus datos móviles o Wi-Fi y vuelve a intentar para abrir el mapa vivo de tu comunidad ecuatoriana."
        desc.font = .systemFont(ofSize: 14, weight: .regular)
        desc.textColor = UIColor(red: 75/255, green: 92/255, blue: 130/255, alpha: 1.0)
        desc.textAlignment = .center
        desc.numberOfLines = 0

        let retryBtn = UIButton(type: .system)
        retryBtn.setTitle("Reintentar conexión", for: .normal)
        retryBtn.setTitleColor(UIColor(red: 9/255, green: 18/255, blue: 51/255, alpha: 1.0), for: .normal)
        retryBtn.titleLabel?.font = .systemFont(ofSize: 15, weight: .bold)
        retryBtn.backgroundColor = UIColor(red: 1.0, green: 209/255, blue: 0.0, alpha: 1.0)
        retryBtn.layer.cornerRadius = 22
        retryBtn.contentEdgeInsets = UIEdgeInsets(top: 12, left: 26, bottom: 12, right: 26)
        retryBtn.addTarget(self, action: #selector(handleRetryTapped), for: .touchUpInside)

        stack.addArrangedSubview(badge)
        stack.addArrangedSubview(title)
        stack.addArrangedSubview(desc)
        stack.setCustomSpacing(20, after: desc)
        stack.addArrangedSubview(retryBtn)

        offlineView.addSubview(stack)
        view.addSubview(offlineView)

        NSLayoutConstraint.activate([
            offlineView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            offlineView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            offlineView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            offlineView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            stack.centerYAnchor.constraint(equalTo: offlineView.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: offlineView.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: offlineView.trailingAnchor, constant: -28)
        ])
    }

    private func startNetworkMonitoring() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let nowOffline = (path.status != .satisfied)
            DispatchQueue.main.async {
                if self.isOffline && !nowOffline && !self.offlineView.isHidden {
                    self.offlineView.isHidden = true
                    self.webView.reload()
                }
                self.isOffline = nowOffline
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    // MARK: - Actions

    @objc private func handlePullToRefresh() {
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.impactOccurred()
        webView.reload()
    }

    @objc private func handleRetryTapped() {
        let gen = UIImpactFeedbackGenerator(style: .medium)
        gen.impactOccurred()
        offlineView.isHidden = true
        if webView.url != nil {
            webView.reload()
        } else {
            webView.load(URLRequest(url: Self.homeURL))
        }
    }

    // MARK: - Native JS Bridge (Share, Haptics, Notifications, External Links)

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.nativeMessageName,
              let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }

        switch action {
        case "haptic":
            let style = (body["style"] as? String) ?? "light"
            triggerHaptic(style: style)
        case "share":
            let title = (body["title"] as? String) ?? "SoyEcuA"
            let text = (body["text"] as? String) ?? ""
            let urlStr = (body["url"] as? String) ?? "https://soyecua.com"
            presentNativeShare(title: title, text: text, urlString: urlStr)
        case "openExternal":
            if let urlStr = body["url"] as? String, let url = URL(string: urlStr) {
                openExternalURL(url)
            }
        case "requestNotifications":
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in }
        case "requestLocation":
            locationManager.requestWhenInUseAuthorization()
        default:
            break
        }
    }

    private func triggerHaptic(style: String) {
        switch style.lowercased() {
        case "success":
            let gen = UINotificationFeedbackGenerator()
            gen.notificationOccurred(.success)
        case "warning":
            let gen = UINotificationFeedbackGenerator()
            gen.notificationOccurred(.warning)
        case "heavy", "long":
            let gen = UIImpactFeedbackGenerator(style: .heavy)
            gen.impactOccurred()
        case "medium":
            let gen = UIImpactFeedbackGenerator(style: .medium)
            gen.impactOccurred()
        default:
            let gen = UIImpactFeedbackGenerator(style: .light)
            gen.impactOccurred()
        }
    }

    private func presentNativeShare(title: String, text: String, urlString: String) {
        var items: [Any] = []
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(text)
        } else if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.append(title)
        }
        if let url = URL(string: urlString) {
            items.append(url)
        }
        guard !items.isEmpty else { return }

        let activityVC = UIActivityViewController(activityItems: items, applicationActivities: nil)
        // Required on iPad to avoid crash on popover presentation
        if let popover = activityVC.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        present(activityVC, animated: true)
    }

    private func openExternalURL(_ url: URL) {
        let scheme = (url.scheme ?? "").lowercased()
        if (scheme == "https" || scheme == "http"),
           let host = url.host?.lowercased(),
           !host.contains("whatsapp.com"),
           !host.contains("wa.me"),
           !host.contains("maps.apple.com"),
           !host.contains("maps.google.com") {
            let safariVC = SFSafariViewController(url: url)
            safariVC.preferredControlTintColor = UIColor(red: 1/255, green: 63/255, blue: 233/255, alpha: 1.0)
            present(safariVC, animated: true)
        } else {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }

        let scheme = (url.scheme ?? "").lowercased()
        if (scheme == "https" || scheme == "http"), isSoyEcuaHost(url.host) {
            if url.path.lowercased().hasSuffix(".apk") {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
            return
        }

        if scheme == "about" || scheme == "blob" || scheme == "data" {
            decisionHandler(.allow)
            return
        }

        if navigationAction.navigationType == .linkActivated || scheme == "tel" || scheme == "mailto" || scheme == "whatsapp" {
            openExternalURL(url)
            decisionHandler(.cancel)
            return
        }

        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        offlineView.isHidden = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        refreshControl.endRefreshing()
        progressView.isHidden = true
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        refreshControl.endRefreshing()
        let nsError = error as NSError
        if nsError.code != NSURLErrorCancelled {
            offlineView.isHidden = false
        }
    }

    // MARK: - WKUIDelegate (Support target="_blank" links & JS alerts/confirms)

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            if isSoyEcuaHost(url.host) {
                webView.load(URLRequest(url: url))
            } else {
                openExternalURL(url)
            }
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        let alert = UIAlertController(title: "SoyEcuA", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Aceptar", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = UIAlertController(title: "SoyEcuA", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancelar", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "Confirmar", style: .destructive) { _ in completionHandler(true) })
        present(alert, animated: true)
    }
}
