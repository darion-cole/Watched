// Self-updater: checks the latest GitHub release of darion-cole/Watched, downloads it,
// swaps it in place of the running app, and relaunches.
// The repo is private, so a read-only fine-grained token is stored in
// ~/Library/Application Support/Watched/github-token (mode 600).
// (Not the Keychain: every build is ad-hoc signed, so Keychain would re-prompt after each update.)

import Cocoa

let repoAPI = "https://api.github.com/repos/darion-cole/Watched"
let askedForTokenKey = "askedForGitHubToken"

struct Release: Decodable {
    struct Asset: Decodable { let name: String; let url: String }
    let tag_name: String
    let assets: [Asset]
}

/// Drops the GitHub token when GitHub redirects the download to its storage host.
final class StripAuthOnRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        var r = request
        if r.url?.host != "api.github.com" { r.setValue(nil, forHTTPHeaderField: "Authorization") }
        return r
    }
}

@MainActor
final class Updater: NSObject {
    static let shared = Updater()

    private let session = URLSession(configuration: .ephemeral, delegate: StripAuthOnRedirect(), delegateQueue: nil)
    private var isChecking = false
    private var timer: Timer?

    var currentBuild: Int { Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0 }

    private var tokenURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Watched", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("github-token")
    }

    var token: String? {
        get {
            let t = (try? String(contentsOf: tokenURL, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (t?.isEmpty ?? true) ? nil : t
        }
        set {
            if let v = newValue?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
                try? v.write(to: tokenURL, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
            } else {
                try? FileManager.default.removeItem(at: tokenURL)
            }
        }
    }

    /// Called once the first page has loaded; checks then and every 6 hours while the app is open.
    func start() {
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await check(userInitiated: false)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in
            Task { @MainActor in await Updater.shared.check(userInitiated: false) }
        }
    }

    @objc func checkNow(_ sender: Any?) { Task { await check(userInitiated: true) } }
    @objc func setToken(_ sender: Any?) { Task { await promptForToken() } }

    /// Shows an alert as a sheet on the main window, so it never freezes the page behind it.
    private func present(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        guard let w = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible }) else {
            return alert.runModal()
        }
        if let existing = w.attachedSheet { w.endSheet(existing) }
        return await withCheckedContinuation { cont in
            alert.beginSheetModal(for: w) { cont.resume(returning: $0) }
        }
    }

    func check(userInitiated: Bool) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        var req = URLRequest(url: URL(string: repoAPI + "/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let t = token { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }

        do {
            let (data, resp) = try await session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0

            if [401, 403, 404].contains(status) {
                // Private repo without a (valid) token. Ask once automatically, or whenever the user asks.
                if userInitiated || !UserDefaults.standard.bool(forKey: askedForTokenKey) {
                    UserDefaults.standard.set(true, forKey: askedForTokenKey)
                    await promptForToken()
                }
                return
            }
            guard status == 200 else { throw URLError(.badServerResponse) }

            let release = try JSONDecoder().decode(Release.self, from: data)
            let latest = Int(release.tag_name.replacingOccurrences(of: "build-", with: "")) ?? 0
            guard latest > currentBuild,
                  let asset = release.assets.first(where: { $0.name.hasSuffix(".zip") }) else {
                if userInitiated { await inform("You're up to date", "You have the latest version (build \(currentBuild)).") }
                return
            }

            let alert = NSAlert()
            alert.messageText = "A new version of Watched is available"
            alert.informativeText = "Build \(latest) is ready (you have build \(currentBuild)). Install it and relaunch now?"
            alert.addButton(withTitle: "Install and Relaunch")
            alert.addButton(withTitle: "Later")
            if await present(alert) == .alertFirstButtonReturn {
                try await install(assetURL: asset.url)
            }
        } catch {
            if userInitiated { await inform("Couldn't check for updates", error.localizedDescription) }
        }
    }

    private func install(assetURL: String) async throws {
        let current = Bundle.main.bundleURL
        if current.path.contains("/AppTranslocation/") {
            await inform("Move Watched to Applications first",
                   "macOS is running Watched from a temporary location, so it can't update itself. " +
                   "Drag it into Applications, run the quarantine command once, and reopen it.")
            return
        }

        var req = URLRequest(url: URL(string: assetURL)!)
        req.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        if let t = token { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        let (downloaded, resp) = try await session.download(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }

        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("WatchedUpdate-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let zip = work.appendingPathComponent("Watched.zip")
        try fm.moveItem(at: downloaded, to: zip)
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path])

        let newApp = work.appendingPathComponent("Watched.app")
        guard fm.fileExists(atPath: newApp.path) else { throw URLError(.cannotDecodeContentData) }

        // Once this process exits: back up the old app, move the new one in (restore on failure), relaunch.
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
        rm -rf "$1.old"
        mv "$1" "$1.old" || exit 1
        if mv "$2" "$1"; then rm -rf "$1.old"; else mv "$1.old" "$1"; fi
        xattr -dr com.apple.quarantine "$1" 2>/dev/null
        open "$1"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "sh", current.path, newApp.path]
        try p.run()
        NSApp.terminate(nil)
    }

    private func run(_ path: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw URLError(.cannotDecodeContentData) }
    }

    func promptForToken() async {
        let alert = NSAlert()
        alert.messageText = "Connect Watched to GitHub for updates"
        alert.informativeText = """
        Your Watched repo is private, so automatic updates need a read-only GitHub token.

        Click "Create Token…", choose "Only select repositories" → darion-cole/Watched, \
        set Repository permissions → Contents to "Read-only", then paste the token here.
        """
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "github_pat_…"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Create Token…")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field

        switch await present(alert) {
        case .alertFirstButtonReturn:
            token = field.stringValue
            Task { await self.check(userInitiated: true) }
        case .alertSecondButtonReturn:
            NSWorkspace.shared.open(URL(string: "https://github.com/settings/personal-access-tokens/new")!)
            await promptForToken()
        default:
            break
        }
    }

    private func inform(_ title: String, _ text: String) async {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        _ = await present(a)
    }
}
