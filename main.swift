// Watched — a lightweight native macOS wrapper for watched.cx
// - Native WebKit (fast, low memory, hardware video decode)
// - Self-updating ad/tracker blocker (toggle in View menu)
// - Resumes on the page you were last on
// - Space / ← / → / F control whichever video player the site uses
// - Routes through Cloudflare WARP's local proxy if it's running in Proxy mode,
//   otherwise connects directly (which is still tunneled when WARP is in normal mode)
// - Hides the Anime section, blocks pop-ups and off-site redirects
// Requires macOS 14+.

import Cocoa
import WebKit
import Network

// MARK: - Settings

let homeURL = URL(string: "https://watched.cx/home")!
/// Hosts allowed to load in the main window. Add one here if a login/redirect breaks.
let allowedHosts = ["watched.cx"]
/// Bot-check pages the site may send you through ("I am human").
let challengeHosts = ["ddos-guard.net", "challenges.cloudflare.com"]
/// Default port for WARP's local SOCKS5 proxy (`warp-cli mode proxy`).
let warpProxyPort: UInt16 = 40000
let blockAdsKey = "blockAds"
let lastURLKey = "lastURL"
let extraHostsKey = "extraHosts"

// MARK: - Helpers

func hostMatches(_ host: String, _ list: [String]) -> Bool {
    let h = host.lowercased()
    return list.contains { h == $0 || h.hasSuffix("." + $0) }
}

func isAllowedHost(_ host: String) -> Bool {
    let extra = UserDefaults.standard.stringArray(forKey: extraHostsKey) ?? []
    return hostMatches(host, allowedHosts + extra + challengeHosts)
}

/// True if something is listening on 127.0.0.1:warpProxyPort (i.e. WARP proxy mode is on).
func warpProxyAvailable() -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = warpProxyPort.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let result = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    return result == 0
}

let reduceEffectsKey = "reduceEffects"

/// Hides Anime links with plain CSS. Deliberately avoids :has(), which forces WebKit to
/// re-check selectors when big pages (like Home) are torn down.
let hideAnimeJS = """
(function () {
  var s = document.createElement('style');
  s.textContent = 'a[href^="/anime"], a[href*="watched.cx/anime"] { display: none !important; }';
  document.documentElement.appendChild(s);
})();
"""

/// Swaps the site's frosted-glass blur on its nav bars for a solid bar. Live blur over the
/// image-heavy Home page is the most expensive thing WebKit draws there.
let reduceEffectsJS = """
(function () {
  var s = document.createElement('style');
  s.textContent = 'nav[style*="backdrop-filter"], [data-nav-glass] {' +
    ' backdrop-filter: none !important; -webkit-backdrop-filter: none !important;' +
    ' background-color: rgba(10, 10, 12, 0.92) !important; }';
  document.documentElement.appendChild(s);
})();
"""

/// Keyboard controls that work with any player, including ones inside cross-site iframes.
/// Injected into every frame. A key press goes to the frame that has the video; if the
/// focused frame has none, the top page relays the command to all frames.
let keyControlsJS = """
(function () {
  if (window.__watchedKeys) return;
  window.__watchedKeys = true;
  var K = '__watchedKey';
  var isTop = window === window.top;
  var seenVideo = false;
  var map = { ' ': 'toggle', 'ArrowLeft': 'back', 'ArrowRight': 'fwd', 'f': 'full', 'F': 'full' };

  function videos() { return Array.prototype.slice.call(document.querySelectorAll('video')); }
  function mainVideo() {
    var vs = videos().filter(function (v) { return v.readyState > 0 || v.currentSrc; });
    if (!vs.length) return null;
    var playing = vs.filter(function (v) { return !v.paused && !v.ended; });
    var pool = playing.length ? playing : vs;
    return pool.reduce(function (a, b) {
      return (b.clientWidth * b.clientHeight > a.clientWidth * a.clientHeight) ? b : a;
    });
  }
  function nativeFullscreen() {
    try { window.webkit.messageHandlers.watched.postMessage('toggleFullscreen'); } catch (e) {}
  }
  function act(cmd) {
    var v = mainVideo();
    if (!v) return false;
    if (cmd === 'toggle') {
      if (v.paused) { var p = v.play(); if (p && p.catch) p.catch(function () {}); } else { v.pause(); }
    } else if (cmd === 'back') {
      v.currentTime = Math.max(0, v.currentTime - 10);
    } else if (cmd === 'fwd') {
      v.currentTime = isFinite(v.duration) ? Math.min(v.duration - 0.5, v.currentTime + 10) : v.currentTime + 10;
    } else if (cmd === 'full') {
      var fsEl = document.fullscreenElement || document.webkitFullscreenElement;
      if (fsEl) {
        (document.exitFullscreen || document.webkitExitFullscreen).call(document);
      } else {
        var req = v.requestFullscreen || v.webkitRequestFullscreen;
        if (!req) { nativeFullscreen(); return true; }
        try {
          var r = req.call(v);
          if (r && r.catch) r.catch(nativeFullscreen);
        } catch (e) { nativeFullscreen(); }
      }
    }
    return true;
  }
  function relay(msg) {
    for (var i = 0; i < window.frames.length; i++) {
      try { window.frames[i].postMessage(msg, '*'); } catch (e) {}
    }
  }
  function typing(t) {
    if (!t) return false;
    var tag = (t.tagName || '').toLowerCase();
    return tag === 'input' || tag === 'textarea' || tag === 'select' || t.isContentEditable;
  }

  // Frames tell the top page a video exists, so Space only gets taken over on video pages.
  function report() { try { window.top.postMessage({ [K]: 'seen' }, '*'); } catch (e) {} }
  document.addEventListener('loadedmetadata', report, true);
  document.addEventListener('play', report, true);

  window.addEventListener('message', function (e) {
    var d = e.data;
    if (!d || typeof d !== 'object' || !d[K]) return;
    if (d[K] === 'seen') { if (isTop) seenVideo = true; return; }
    if (d[K] === 'run') { act(d.cmd); relay(d); }
  });

  window.addEventListener('keydown', function (e) {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    var cmd = map[e.key];
    if (!cmd || typing(e.target) || typing(document.activeElement)) return;
    var here = mainVideo();
    var remote = isTop && seenVideo && document.querySelector('iframe');
    if (!here && !remote) return;
    e.preventDefault();
    e.stopImmediatePropagation();
    if (e.repeat && cmd !== 'back' && cmd !== 'fwd') return;
    if (here) { act(cmd); } else { relay({ [K]: 'run', cmd: cmd }); }
  }, true);
})();
"""

/// Thin loading bar along the top edge so slow loads don't look like a freeze.
final class ProgressBar: NSView {
    var progress: Double = 0 { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlAccentColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width * progress, height: bounds.height).fill()
    }
}

/// Shown instead of a blank window when a page can't load.
final class StatusOverlay: NSView {
    let titleLabel = NSTextField(labelWithString: "")
    let detailLabel = NSTextField(wrappingLabelWithString: "")
    let retryButton = NSButton(title: "Try Again", target: nil, action: nil)
    let homeButton = NSButton(title: "Go Home", target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.07, alpha: 1).cgColor
        titleLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.alignment = .center
        detailLabel.textColor = NSColor(calibratedWhite: 0.75, alpha: 1)
        detailLabel.alignment = .center
        detailLabel.preferredMaxLayoutWidth = 460
        let buttons = NSStackView(views: [retryButton, homeButton])
        buttons.spacing = 12
        let stack = NSStackView(views: [titleLabel, detailLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    var window: NSWindow!
    var webView: WKWebView!
    let progressBar = ProgressBar()
    let overlay = StatusOverlay()
    var observers: [NSKeyValueObservation] = []
    var blockMenuItem: NSMenuItem!
    var routeLabel = "direct"

    var awaitingCommit = false        // true from our own load() until the page starts rendering
    var lastTarget = homeURL
    var watchdog: Timer?
    var didFirstFinish = false
    var refreshTimer: Timer?

    var blockAds: Bool { UserDefaults.standard.bool(forKey: blockAdsKey) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: [blockAdsKey: true, reduceEffectsKey: true])

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()            // persistent cache + logins
        config.preferences.isElementFullscreenEnabled = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"

        if warpProxyAvailable() {
            let endpoint = NWEndpoint.hostPort(host: "127.0.0.1",
                                               port: NWEndpoint.Port(rawValue: warpProxyPort)!)
            config.websiteDataStore.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: endpoint)]
            routeLabel = "via WARP proxy"
        }

        let ucc = config.userContentController
        installUserScripts(ucc)
        ucc.add(self, name: "watched")

        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.underPageBackgroundColor = .black   // no white flash while pages load
        webView.isInspectable = true                // Safari ▸ Develop menu can inspect the app

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.title = "Watched — \(routeLabel)"

        let container = NSView(frame: window.contentRect(forFrameRect: window.frame))
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)

        overlay.frame = container.bounds
        overlay.autoresizingMask = [.width, .height]
        overlay.isHidden = true
        overlay.retryButton.target = self
        overlay.retryButton.action = #selector(retry(_:))
        overlay.homeButton.target = self
        overlay.homeButton.action = #selector(goHome(_:))
        container.addSubview(overlay)

        progressBar.frame = NSRect(x: 0, y: container.bounds.height - 3, width: container.bounds.width, height: 3)
        progressBar.autoresizingMask = [.width, .minYMargin]
        container.addSubview(progressBar)
        window.contentView = container

        window.center()
        window.setFrameAutosaveName("WatchedMainWindow")
        window.makeKeyAndOrderFront(nil)

        observers.append(webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor in self?.updateProgress(wv.estimatedProgress) }
        })
        // Also catches in-page (single-page-app) route changes that never fire a navigation.
        observers.append(webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor in self?.urlChanged(wv.url) }
        })

        buildMenu()
        NSApp.activate(ignoringOtherApps: true)

        Task { @MainActor in
            await Blocker.shared.prepare()      // reuses last run's compiled list: near-instant
            self.applyBlocker()
            self.load(self.resumeURL() ?? homeURL)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: Page scripts

    func installUserScripts(_ ucc: WKUserContentController) {
        ucc.removeAllUserScripts()
        ucc.addUserScript(WKUserScript(source: hideAnimeJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if UserDefaults.standard.bool(forKey: reduceEffectsKey) {
            ucc.addUserScript(WKUserScript(source: reduceEffectsJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        ucc.addUserScript(WKUserScript(source: keyControlsJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }

    @objc func toggleReduceEffects(_ sender: NSMenuItem) {
        let on = !UserDefaults.standard.bool(forKey: reduceEffectsKey)
        UserDefaults.standard.set(on, forKey: reduceEffectsKey)
        sender.state = on ? .on : .off
        installUserScripts(webView.configuration.userContentController)
        webView.reload()
    }

    // MARK: Loading

    func resumeURL() -> URL? {
        guard let s = UserDefaults.standard.string(forKey: lastURLKey), let url = URL(string: s),
              let host = url.host, isAllowedHost(host), !hostMatches(host, challengeHosts),
              !url.path.lowercased().hasPrefix("/anime") else { return nil }
        return url
    }

    func load(_ url: URL) {
        lastTarget = url
        awaitingCommit = true
        overlay.isHidden = true
        webView.load(URLRequest(url: url))
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.watchdogFired() }
        }
    }

    func watchdogFired() {
        guard awaitingCommit else { return }
        showOverlay("Still loading…",
                    "The site hasn't responded after 25 seconds (\(routeLabel)). On school Wi-Fi, make sure WARP is connected.")
    }

    func showOverlay(_ title: String, _ detail: String) {
        overlay.titleLabel.stringValue = title
        overlay.detailLabel.stringValue = detail
        overlay.isHidden = false
        progressBar.isHidden = true
    }

    @objc func retry(_ sender: Any?) { load(lastTarget) }
    @objc func goHome(_ sender: Any?) { load(homeURL) }
    @objc func reloadPage(_ sender: Any?) {
        if overlay.isHidden { webView.reload() } else { load(lastTarget) }
    }
    @objc func back(_ sender: Any?) { webView.goBack() }
    @objc func forward(_ sender: Any?) { webView.goForward() }

    // MARK: Ad blocking

    func applyBlocker() {
        let ucc = webView.configuration.userContentController
        ucc.removeAllContentRuleLists()
        if blockAds, let list = Blocker.shared.list { ucc.add(list) }
    }

    func refreshBlocklist() {
        Task { @MainActor in
            if await Blocker.shared.refresh(token: Updater.shared.token) { self.applyBlocker() }
        }
    }

    @objc func toggleBlockAds(_ sender: NSMenuItem) {
        UserDefaults.standard.set(!blockAds, forKey: blockAdsKey)
        sender.state = blockAds ? .on : .off
        applyBlocker()
        webView.reload()
    }

    // MARK: Progress / routing

    func updateProgress(_ p: Double) {
        progressBar.progress = p
        progressBar.isHidden = p >= 1.0 || !overlay.isHidden
    }

    func urlChanged(_ url: URL?) {
        guard let url, let host = url.host, isAllowedHost(host), !hostMatches(host, challengeHosts) else { return }
        if url.path.lowercased().hasPrefix("/anime") { load(homeURL); return }
        UserDefaults.standard.set(url.absoluteString, forKey: lastURLKey)   // resume here next launch
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame ?? true,
              let host = action.request.url?.host?.lowercased() else { return .allow }   // player iframes untouched
        if isAllowedHost(host) { return .allow }
        // A server redirect during our own load (e.g. the site moving to a new domain): follow and remember it.
        if awaitingCommit && action.navigationType == .other {
            var extra = UserDefaults.standard.stringArray(forKey: extraHostsKey) ?? []
            extra.append(host)
            UserDefaults.standard.set(extra, forKey: extraHostsKey)
            return .allow
        }
        return .cancel   // ad redirects
    }

    // Pop-ups: same-site links open in the main window, everything else is dropped.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, let host = url.host, isAllowedHost(host) {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        awaitingCommit = false
        watchdog?.invalidate()
        overlay.isHidden = true
        window.title = "Watched — \(routeLabel)"
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !didFirstFinish else { return }
        didFirstFinish = true
        // Background work waits until the first page is up, so it never slows startup.
        Updater.shared.start()
        refreshBlocklist()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshBlocklist() }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleError(error)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleError(error)
    }

    func handleError(_ error: Error) {
        let code = (error as NSError).code
        if code == NSURLErrorCancelled { return }     // a newer load replaced this one
        guard awaitingCommit else { return }           // only matters if nothing is on screen yet
        awaitingCommit = false
        watchdog?.invalidate()
        showOverlay("Couldn't load Watched",
                    "\(error.localizedDescription) (\(routeLabel)). On school Wi-Fi, make sure WARP is connected.")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        load(webView.url ?? lastTarget)   // recover from a crashed page instead of going blank
    }

    // MARK: Messages from page scripts

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.body as? String == "toggleFullscreen" { window.toggleFullScreen(nil) }
    }

    // MARK: Menu

    func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        let upd = NSMenuItem(title: "Check for Updates…", action: #selector(Updater.checkNow(_:)), keyEquivalent: "")
        upd.target = Updater.shared
        appMenu.addItem(upd)
        let tok = NSMenuItem(title: "GitHub Token for Updates…", action: #selector(Updater.setToken(_:)), keyEquivalent: "")
        tok.target = Updater.shared
        appMenu.addItem(tok)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Watched", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Watched", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        // Needed so ⌘C / ⌘V / ⌘A work in the search box.
        let editItem = NSMenuItem(); main.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        for (title, sel, key) in [("Home", #selector(goHome(_:)), "H"),
                                  ("Reload", #selector(reloadPage(_:)), "r"),
                                  ("Back", #selector(back(_:)), "["),
                                  ("Forward", #selector(forward(_:)), "]")] {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            item.target = self
            viewMenu.addItem(item)
        }
        viewMenu.addItem(.separator())
        let cast = NSMenuItem(title: "Cast with Chrome…", action: #selector(castWithChrome(_:)), keyEquivalent: "C")
        cast.target = self
        viewMenu.addItem(cast)
        viewMenu.addItem(.separator())
        blockMenuItem = NSMenuItem(title: "Block Ads & Trackers", action: #selector(toggleBlockAds(_:)), keyEquivalent: "")
        blockMenuItem.target = self
        blockMenuItem.state = blockAds ? .on : .off
        viewMenu.addItem(blockMenuItem)
        let fx = NSMenuItem(title: "Reduce Visual Effects (Faster)", action: #selector(toggleReduceEffects(_:)), keyEquivalent: "")
        fx.target = self
        fx.state = UserDefaults.standard.bool(forKey: reduceEffectsKey) ? .on : .off
        viewMenu.addItem(fx)
        viewMenu.addItem(.separator())
        let fs = NSMenuItem(title: "Toggle Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fs.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(fs)
        viewItem.submenu = viewMenu

        NSApp.mainMenu = main
    }

    /// Chromecast only works through Chrome's built-in Cast support, which WebKit doesn't have.
    /// This hands the current page to Chrome so the site's Cast button works there.
    @objc func castWithChrome(_ sender: Any?) {
        let url = webView.url ?? homeURL
        guard let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") else {
            let alert = NSAlert()
            alert.messageText = "Google Chrome isn't installed"
            alert.informativeText = "Chromecast needs Chrome's built-in Cast support. Install Chrome, then try again."
            alert.beginSheetModal(for: window) { _ in }
            return
        }
        webView.evaluateJavaScript("document.querySelectorAll('video').forEach(v => v.pause())")
        NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
    }
}

@main
struct WatchedMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}
