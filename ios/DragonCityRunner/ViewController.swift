import UIKit
import WebKit

final class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
  private let localServer = LocalGameServer()
  private var webView: WKWebView!
  private let activityIndicator = UIActivityIndicatorView(style: .large)
  private let statusLabel = UILabel()
  private let errorStack = UIStackView()
  private let errorLabel = UILabel()
  private var activeURL: URL?
  private var webContentCrashCount = 0
  private var lastWebContentCrashAt: Date?

  override var prefersStatusBarHidden: Bool {
    return true
  }

  override var prefersHomeIndicatorAutoHidden: Bool {
    return true
  }

  override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
    return .landscape
  }

  override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
    return .landscapeRight
  }

  override var shouldAutorotate: Bool {
    return true
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = UIColor(red: 11 / 255, green: 17 / 255, blue: 30 / 255, alpha: 1)

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleWillEnterForeground),
      name: UIApplication.willEnterForegroundNotification,
      object: nil
    )

    setupWebView()
    setupOverlay()
    startAndLoadGame()
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  @objc private func handleWillEnterForeground() {
    localServer.ensureRunning()
  }

  private func setupWebView() {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .default()
    config.allowsInlineMediaPlayback = true
    config.allowsAirPlayForMediaPlayback = false
    config.mediaTypesRequiringUserActionForPlayback = []
    config.defaultWebpagePreferences.allowsContentJavaScript = true

    if #available(iOS 15.0, *) {
      config.upgradeKnownHostsToHTTPS = false
    }

    webView = WKWebView(frame: .zero, configuration: config)
    webView.translatesAutoresizingMaskIntoConstraints = false
    webView.navigationDelegate = self
    webView.uiDelegate = self
    webView.isOpaque = false
    webView.backgroundColor = UIColor(red: 11 / 255, green: 17 / 255, blue: 30 / 255, alpha: 1)
    webView.scrollView.backgroundColor = UIColor(red: 11 / 255, green: 17 / 255, blue: 30 / 255, alpha: 1)
    webView.scrollView.contentInsetAdjustmentBehavior = .never
    webView.scrollView.bounces = false
    webView.scrollView.isScrollEnabled = false
    webView.scrollView.minimumZoomScale = 1.0
    webView.scrollView.maximumZoomScale = 1.0
    webView.allowsBackForwardNavigationGestures = false

    view.addSubview(webView)
    NSLayoutConstraint.activate([
      webView.topAnchor.constraint(equalTo: view.topAnchor),
      webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
    ])
  }

  private func setupOverlay() {
    activityIndicator.translatesAutoresizingMaskIntoConstraints = false
    activityIndicator.color = UIColor(red: 245 / 255, green: 158 / 255, blue: 11 / 255, alpha: 1)
    activityIndicator.hidesWhenStopped = true

    statusLabel.translatesAutoresizingMaskIntoConstraints = false
    statusLabel.text = "Iniciando Dragon City 5.1.1..."
    statusLabel.textColor = UIColor(white: 0.88, alpha: 1)
    statusLabel.font = UIFont.systemFont(ofSize: 15, weight: .medium)
    statusLabel.textAlignment = .center

    errorLabel.textColor = UIColor(white: 0.92, alpha: 1)
    errorLabel.font = UIFont.systemFont(ofSize: 14, weight: .regular)
    errorLabel.textAlignment = .center
    errorLabel.numberOfLines = 0

    let retryButton = UIButton(type: .system)
    retryButton.setTitle("Reintentar", for: .normal)
    retryButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
    retryButton.setTitleColor(.black, for: .normal)
    retryButton.backgroundColor = UIColor(red: 245 / 255, green: 158 / 255, blue: 11 / 255, alpha: 1)
    retryButton.layer.cornerRadius = 10
    retryButton.contentEdgeInsets = UIEdgeInsets(top: 10, left: 22, bottom: 10, right: 22)
    retryButton.addTarget(self, action: #selector(handleRetry), for: .touchUpInside)

    errorStack.translatesAutoresizingMaskIntoConstraints = false
    errorStack.axis = .vertical
    errorStack.alignment = .center
    errorStack.spacing = 14
    errorStack.isHidden = true
    errorStack.addArrangedSubview(errorLabel)
    errorStack.addArrangedSubview(retryButton)

    view.addSubview(activityIndicator)
    view.addSubview(statusLabel)
    view.addSubview(errorStack)

    NSLayoutConstraint.activate([
      activityIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      activityIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -14),
      statusLabel.topAnchor.constraint(equalTo: activityIndicator.bottomAnchor, constant: 12),
      statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      errorStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      errorStack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      errorStack.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.72),
    ])
  }

  private func startAndLoadGame() {
    errorStack.isHidden = true
    statusLabel.isHidden = false
    activityIndicator.startAnimating()

    let localIndexURL = Bundle.main.resourceURL?.appendingPathComponent("WebApp/dist/index.html")
    let hasLocalWebApp = localIndexURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false

    if hasLocalWebApp {
      localServer.start { [weak self] result in
        guard let self else { return }
        switch result {
        case .success(let port):
          guard let url = URL(string: "http://127.0.0.1:\(port)/?ios=1") else {
            self.showError("URL local invalida.")
            return
          }
          self.loadURL(url)
        case .failure(let err):
          self.showError("No se pudo iniciar el servidor local:\n\(err.localizedDescription)")
        }
      }
      return
    }

    if let plistURL = Bundle.main.object(forInfoDictionaryKey: "DCAppURL") as? String,
       let url = URL(string: plistURL.trimmingCharacters(in: .whitespacesAndNewlines)),
       url.scheme == "https" || url.scheme == "http" {
      loadURL(url)
    } else {
      showError("No se encontro WebApp local ni DCAppURL valida.")
    }
  }

  private func loadURL(_ url: URL) {
    activeURL = url
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
    webView.load(request)
  }

  private func showError(_ message: String) {
    activityIndicator.stopAnimating()
    statusLabel.isHidden = true
    errorLabel.text = message
    errorStack.isHidden = false
  }

  @objc private func handleRetry() {
    if let activeURL {
      errorStack.isHidden = true
      statusLabel.isHidden = false
      activityIndicator.startAnimating()
      loadURL(activeURL)
    } else {
      startAndLoadGame()
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    activityIndicator.stopAnimating()
    statusLabel.isHidden = true
    errorStack.isHidden = true
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    showError("No se pudo cargar el juego:\n\(error.localizedDescription)")
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    showError("No se pudo conectar al servidor:\n\(error.localizedDescription)")
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    let now = Date()
    if let last = lastWebContentCrashAt, now.timeIntervalSince(last) < 45 {
      webContentCrashCount += 1
    } else {
      webContentCrashCount = 1
    }
    lastWebContentCrashAt = now

    if webContentCrashCount <= 2 {
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
        self?.startAndLoadGame()
      }
    } else {
      showError("El proceso grafico de WebKit se quedo sin memoria. Toca Reintentar.")
    }
  }

  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
      webView.load(URLRequest(url: url))
    }
    return nil
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptAlertPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping () -> Void
  ) {
    let alert = UIAlertController(title: "Dragon City", message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
    present(alert, animated: true)
  }
}
