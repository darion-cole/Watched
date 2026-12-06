// App core: one always-loaded page ("pane") per top-level section.
// Clicking Home / Movies / Shows / Live TV shows that section's page, which is already
// rendered, instead of making the site tear one page down and build the next.

import Cocoa
import WebKit
import Network

@MainActor
final class Pane {
    let section: String
    let webView: WKWebView
    var awaitingCommit = false        // true from our own load() until the page starts rendering
    var lastTarget: URL
    var watchdog: Timer?
    var error: (title: String, detail: String)?

    init(section: String, webView: WKWebView, lastTarget: URL) {
        self.section = section
        self.webView = webView
        self.lastTarget = lastTarget
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    var window: NSWindow!
    let container = NSView()
    let progressBar = ProgressBar()
    let overlay = StatusOverlay()
    var config: WKWebViewConfiguration!
    var panes: [String: Pane] = [:]
    var current: Pane!
    var observers: [NSKeyValueObservation] = []
    var blockMenuItem: NSMenuItem!
    var routeLabel = "direct"
    var didFirstFinish = false
    var refreshTimer: Timer?

    var blockAds: Bool { UserDefaults.standard.bool(forKey: blockAdsKey) }
    var reduceEffects: Bool { UserDefaults.standard.bool(forKey: reduceEffectsKey) }

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: [blockAdsKey: true, reduceEffectsKey: true])

        config = WKWebViewConfiguration()
        config.websiteDataStore = .default()            // persistent cache + logins, shared by all panes
        config.preferences.isElementFullscreenEnabled = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"

        if warpProxyAvailable() {
            let endpoint = NWEndpoint.hostPort(host: "127.0.0.1",
                                               port: NWEndpoint.Port(rawValue: warpProxyPort)!)
            config.websiteDataStore.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: endpoint)]
            routeLabel = "via WARP"
        }

        // One content controller shared by every pane: scripts, blocker and message handler set once.
        installUserScripts()
        config.userContentController.add(self, name: "watched")

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.title = routeLabel == "direct" ? "Watched" : "Watched — \(routeLabel)"

        container.frame = window.contentRect(forFrameRect: window.frame)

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

        buildMenu()
        NSApp.activate(ignoringOtherApps: true)

        let start = resumeURL() ?? homeURL
        let first = makePane(section(for: start))
        show(first)

        Task { @MainActor in
            await Blocker.shared.prepare()      // reuses last run's compiled list: near-instant
            self.applyBlocker()
            self.load(start, in: first)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: Panes

    func makePane(_ section: String) -> Pane {
        let wv = WKWebView(frame: container.bounds, configuration: config)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.allowsMagnification = true
        wv.underPageBackgroundColor = .black   // no white flash while pages load
        wv.autoresizingMask = [.width, .height]
        wv.isHidden = true
        container.addSubview(wv, positioned: .below, relativeTo: overlay)

        let pane = Pane(section: section, webView: wv, lastTarget: rootURL(section))
        panes[section] = pane

        observers.append(wv.observe(\.estimatedProgress, options: [.new]) { [weak self] w, _ in
            Task { @MainActor in
                guard let self, w === self.current?.webView else { return }
                self.updateProgress(w.estimatedProgress)
            }
        })
        // Also catches in-page (single-page-app) route changes that never fire a navigation.
        observers.append(wv.observe(\.url, options: [.new]) { [weak self] w, _ in
            Task { @MainActor in
                guard let self, w === self.current?.webView else { return }
                self.saveResume(w.url)
            }
        })
        return pane
    }

    func pane(for webView: WKWebView) -> Pane? { panes.values.first { $0.webView === webView } }

    /// Root URL of a section, on whatever domain the site is currently using.
    func rootURL(_ section: String) -> URL {
        let base = current?.webView.url ?? homeURL
        return URL(string: section, relativeTo: base)?.absoluteURL ?? homeURL
    }

    /// Makes a pane the visible one. Media in the pane being hidden is paused.
    func show(_ pane: Pane) {
        if let old = current, old !== pane {
            old.webView.pauseAllMediaPlayback {}
            old.webView.setAllMediaPlaybackSuspended(true) {}
            old.webView.isHidden = true
        }
        current = pane
        pane.webView.setAllMediaPlaybackSuspended(false) {}
        pane.webView.isHidden = false
        window.makeFirstResponder(pane.webView)
        updateProgress(pane.webView.estimatedProgress)
        if let e = pane.error { showOverlay(e.title, e.detail) } else { overlay.isHidden = true }
        saveResume(pane.webView.url)
    }

    /// Clicked a top tab: show its pane, or if already there, go back to that section's main page.
    func switchTo(_ section: String) {
        if current.section == section { goToRoot(current); return }
        if let existing = panes[section] {
            show(existing)
        } else {
            let p = makePane(section)
            show(p)
            load(rootURL(section), in: p)
        }
    }

    func goToRoot(_ pane: Pane) {
        let path = pane.section
        if pane.webView.url?.path == path {
            pane.webView.evaluateJavaScript("window.scrollTo({ top: 0, behavior: 'smooth' })")
            return
        }
        // Use the site's own link so it's an in-page transition, not a full reload.
        let js = """
        (function () {
          var a = Array.prototype.slice.call(document.querySelectorAll('a[href]')).find(function (x) {
            try { return new URL(x.href, location.href).pathname === '\(path)'; } catch (e) { return false; }
          });
          window.__watchedBypass = true;
          if (a) { a.click(); } else { location.href = '\(path)'; }
        })();
        """
        pane.webView.evaluateJavaScript(js)
    }

    /// Loads the other sections quietly in the background, one at a time, after the first page is up.
    func preloadOtherSections() {
        let missing = sections.filter { panes[$0] == nil }
        for (i, s) in missing.enumerated() {
            Timer.scheduledTimer(withTimeInterval: 1.5 * Double(i + 1), repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.panes[s] == nil else { return }
                    let p = self.makePane(s)
                    p.webView.setAllMediaPlaybackSuspended(true) {}
                    self.load(self.rootURL(s), in: p)
                }
            }
        }
    }

    // MARK: Loading

    func resumeURL() -> URL? {
        guard let s = UserDefaults.standard.string(forKey: lastURLKey), let url = URL(string: s),
              let host = url.host, isAllowedHost(host), !hostMatches(host, challengeHosts) else { return nil }
        return url
    }

    func saveResume(_ url: URL?) {
        guard let url, let host = url.host, isAllowedHost(host), !hostMatches(host, challengeHosts) else { return }
        UserDefaults.standard.set(url.absoluteString, forKey: lastURLKey)
    }

    func load(_ url: URL, in pane: Pane) {
        pane.lastTarget = url
        pane.awaitingCommit = true
        pane.error = nil
        if pane === current { overlay.isHidden = true }
        pane.webView.load(URLRequest(url: url))
        pane.watchdog?.invalidate()
        pane.watchdog = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self, weak pane] _ in
            Task { @MainActor in
                guard let self, let pane, pane.awaitingCommit else { return }
                self.setError(pane, "Still loading…",
                              "The site hasn't responded after 25 seconds. Check your internet connection. " +
                              "If the site is blocked on your network, a VPN such as Cloudflare WARP (1.1.1.1) can help.")
            }
        }
    }

    func setError(_ pane: Pane, _ title: String, _ detail: String) {
        pane.error = (title, detail)
        if pane === current { showOverlay(title, detail) }
    }

    func showOverlay(_ title: String, _ detail: String) {
        overlay.titleLabel.stringValue = title
        overlay.detailLabel.stringValue = detail
        overlay.isHidden = false
        progressBar.isHidden = true
    }

    func reloadAllPanes() {
        for p in panes.values where p.webView.url != nil { p.webView.reload() }
    }

    @objc func retry(_ sender: Any?) { load(current.lastTarget, in: current) }
    @objc func goHome(_ sender: Any?) { switchTo("/home") }
    @objc func reloadPage(_ sender: Any?) {
        if overlay.isHidden { current.webView.reload() } else { load(current.lastTarget, in: current) }
    }
    @objc func back(_ sender: Any?) { current.webView.goBack() }
    @objc func forward(_ sender: Any?) { current.webView.goForward() }

    // MARK: Page scripts / ad blocking

    func installUserScripts() {
        let ucc = config.userContentController
        ucc.removeAllUserScripts()
        ucc.addUserScript(WKUserScript(source: sectionLinksJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if reduceEffects {
            ucc.addUserScript(WKUserScript(source: reduceEffectsJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        ucc.addUserScript(WKUserScript(source: keyControlsJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }

    func applyBlocker() {
        let ucc = config.userContentController
        ucc.removeAllContentRuleLists()
        if blockAds, let list = Blocker.shared.list { ucc.add(list) }
    }

    func refreshBlocklist() {
        Task { @MainActor in
            if await Blocker.shared.refresh() { self.applyBlocker() }
        }
    }

    @objc func toggleBlockAds(_ sender: NSMenuItem) {
        UserDefaults.standard.set(!blockAds, forKey: blockAdsKey)
        sender.state = blockAds ? .on : .off
        applyBlocker()
        reloadAllPanes()
    }

    @objc func toggleReduceEffects(_ sender: NSMenuItem) {
        UserDefaults.standard.set(!reduceEffects, forKey: reduceEffectsKey)
        sender.state = reduceEffects ? .on : .off
        installUserScripts()
        reloadAllPanes()
    }

    func updateProgress(_ p: Double) {
        progressBar.progress = p
        progressBar.isHidden = p >= 1.0 || !overlay.isHidden
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame ?? true,
              let host = action.request.url?.host?.lowercased() else { return .allow }   // player iframes untouched
        if isAllowedHost(host) { return .allow }
        // A server redirect during our own load (e.g. the site moving to a new domain): follow and remember it.
        if pane(for: webView)?.awaitingCommit == true && action.navigationType == .other {
            var extra = UserDefaults.standard.stringArray(forKey: extraHostsKey) ?? []
            extra.append(host)
            UserDefaults.standard.set(extra, forKey: extraHostsKey)
            return .allow
        }
        return .cancel   // ad redirects
    }

    // Pop-ups: same-site links open in the same page, everything else is dropped.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, let host = url.host, isAllowedHost(host) {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let p = pane(for: webView) else { return }
        p.awaitingCommit = false
        p.watchdog?.invalidate()
        p.error = nil
        if p === current { overlay.isHidden = true }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let p = pane(for: webView), p !== current {
            webView.pauseAllMediaPlayback {}               // background panes stay silent
            webView.setAllMediaPlaybackSuspended(true) {}
        }
        guard !didFirstFinish else { return }
        didFirstFinish = true
        // Background work waits until the first page is up, so it never slows startup.
        preloadOtherSections()
        Updater.shared.start()
        refreshBlocklist()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshBlocklist() }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleError(error, webView)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleError(error, webView)
    }

    func handleError(_ error: Error, _ webView: WKWebView) {
        guard let p = pane(for: webView) else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }   // a newer load replaced this one
        guard p.awaitingCommit else { return }                         // only matters if nothing is on screen
        p.awaitingCommit = false
        p.watchdog?.invalidate()
        setError(p, "Couldn't load Watched",
                 "\(error.localizedDescription) Check your internet connection. " +
                 "If the site is blocked on your network, a VPN such as Cloudflare WARP (1.1.1.1) can help.")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let p = pane(for: webView) else { return }
        load(webView.url ?? p.lastTarget, in: p)   // recover from a crashed page instead of going blank
    }

    // MARK: Messages from page scripts

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.body as? String == "toggleFullscreen" {
            window.toggleFullScreen(nil)
        } else if let body = message.body as? [String: Any], let s = body["section"] as? String,
                  sections.contains(s), message.webView === current.webView {
            switchTo(s)
        }
    }

    // MARK: Menu

    func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        let about = NSMenuItem(title: "About Watched", action: #selector(showAbout(_:)), keyEquivalent: "")
        about.target = self
        appMenu.addItem(about)
        appMenu.addItem(.separator())
        let upd = NSMenuItem(title: "Check for Updates…", action: #selector(Updater.checkNow(_:)), keyEquivalent: "")
        upd.target = Updater.shared
        appMenu.addItem(upd)
        let kofi = NSMenuItem(title: "Support Watched on Ko-fi…", action: #selector(openKofi(_:)), keyEquivalent: "")
        kofi.target = self
        appMenu.addItem(kofi)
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
        fx.state = reduceEffects ? .on : .off
        viewMenu.addItem(fx)
        viewMenu.addItem(.separator())
        let fs = NSMenuItem(title: "Toggle Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fs.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(fs)
        viewItem.submenu = viewMenu

        NSApp.mainMenu = main
    }

    @objc func openKofi(_ sender: Any?) { NSWorkspace.shared.open(kofiURL) }

    @objc func showAbout(_ sender: Any?) {
        let credits = NSMutableAttributedString(
            string: "A fast, native Mac app for watched.cx.\nNot affiliated with watched.cx.\n\n",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        credits.append(NSAttributedString(string: "Support Watched on Ko-fi",
                                          attributes: [.link: kofiURL, .font: NSFont.systemFont(ofSize: 11)]))
        credits.append(NSAttributedString(string: "   ·   ", attributes: [.font: NSFont.systemFont(ofSize: 11)]))
        credits.append(NSAttributedString(string: "Source on GitHub",
                                          attributes: [.link: URL(string: "https://github.com/darion-cole/Watched")!,
                                                       .font: NSFont.systemFont(ofSize: 11)]))
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        credits.addAttribute(.paragraphStyle, value: centered, range: NSRange(location: 0, length: credits.length))
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Chromecast only works through Chrome's built-in Cast support, which WebKit doesn't have.
    /// This hands the current page to Chrome so the site's Cast button works there.
    @objc func castWithChrome(_ sender: Any?) {
        let url = current.webView.url ?? homeURL
        guard let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") else {
            let alert = NSAlert()
            alert.messageText = "Google Chrome isn't installed"
            alert.informativeText = "Chromecast needs Chrome's built-in Cast support. Install Chrome, then try again."
            alert.beginSheetModal(for: window) { _ in }
            return
        }
        current.webView.pauseAllMediaPlayback {}
        NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
    }
}
