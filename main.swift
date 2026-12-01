// Watched — a lightweight native macOS wrapper for watched.cx
// - Native WebKit (fast, low memory, hardware video decode)
// - Self-updating ad/tracker blocker (toggle in View menu)
// - Resumes on the page you were last on
// - Space / ← / → / F control whichever video player the site uses
// - Routes through Cloudflare WARP's local proxy if it's running in Proxy mode,
//   otherwise connects directly (which is still tunneled when WARP is in normal mode)
// - Blocks pop-ups and off-site redirects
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

/// Top-level sections. Each gets its own always-loaded page, so switching between them is instant.
let sections = ["/home", "/movies", "/shows", "/live"]

/// Which section a URL belongs to (so a resumed or deep page lands in the right tab).
func section(for url: URL) -> String {
    let p = url.path.lowercased()
    if sections.contains(p) { return p }
    if p.hasPrefix("/movie") { return "/movies" }
    if p.hasPrefix("/show") || p.hasPrefix("/tv") || p.hasPrefix("/series") { return "/shows" }
    if p.hasPrefix("/live") { return "/live" }
    return "/home"
}

/// Catches clicks on links to a section's root (Home, Movies, Shows, Live TV) and hands them
/// to the app, which shows that section's already-loaded page instead of re-rendering.
let sectionLinksJS = """
(function () {
  var roots = { '/home': 1, '/movies': 1, '/shows': 1, '/live': 1 };
  document.addEventListener('click', function (e) {
    if (e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
    var a = e.target && e.target.closest ? e.target.closest('a[href]') : null;
    if (!a) return;
    var u;
    try { u = new URL(a.href, location.href); } catch (x) { return; }
    if (u.host !== location.host || !roots[u.pathname] || u.search) return;
    if (window.__watchedBypass) { window.__watchedBypass = false; return; }
    e.preventDefault();
    e.stopImmediatePropagation();
    try { window.webkit.messageHandlers.watched.postMessage({ section: u.pathname }); } catch (x) {}
  }, true);
})();
"""

/// Swaps the site's frosted-glass blur on its nav bars for a solid bar (live blur over the
/// image-heavy Home page is expensive), and lets Home's off-screen poster rows skip rendering.
let reduceEffectsJS = """
(function () {
  var s = document.createElement('style');
  s.textContent = 'nav[style*="backdrop-filter"], [data-nav-glass] {' +
    ' backdrop-filter: none !important; -webkit-backdrop-filter: none !important;' +
    ' background-color: rgba(10, 10, 12, 0.92) !important; }' +
    /* Home's poster rows: skip layout/paint while off-screen */
    '[class*="carousel_root"], [class*="service-rail_"] {' +
    ' content-visibility: auto; contain-intrinsic-size: auto 320px; }';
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
