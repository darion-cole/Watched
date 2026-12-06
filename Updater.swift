// Self-updater: checks the latest GitHub release of this project, downloads it,
// swaps it in place of the running app, and relaunches. No account or token needed.

import Cocoa

let repoAPI = "https://api.github.com/repos/darion-cole/Watched"
let releasesPage = URL(string: "https://github.com/darion-cole/Watched/releases/latest")!

struct Release: Decodable {
    struct Asset: Decodable { let name: String; let browser_download_url: String }
    let tag_name: String
    let assets: [Asset]
}

@MainActor
final class Updater: NSObject {
    static let shared = Updater()

    private let session = URLSession(configuration: .ephemeral)
    private var isChecking = false
    private var timer: Timer?

    var currentBuild: Int { Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0 }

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

        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }

            let release = try JSONDecoder().decode(Release.self, from: data)
            let latest = Int(release.tag_name.replacingOccurrences(of: "build-", with: "")) ?? 0
            guard latest > currentBuild,
                  let asset = release.assets.first(where: { $0.name.hasSuffix(".zip") }),
                  let assetURL = URL(string: asset.browser_download_url),
                  assetURL.host == "github.com" else {
                if userInitiated { await inform("You're up to date", "You have the latest version (build \(currentBuild)).") }
                return
            }

            let alert = NSAlert()
            alert.messageText = "A new version of Watched is available"
            alert.informativeText = "Build \(latest) is ready (you have build \(currentBuild)). Install it and relaunch now?"
            alert.addButton(withTitle: "Install and Relaunch")
            alert.addButton(withTitle: "Later")
            if await present(alert) == .alertFirstButtonReturn {
                try await install(from: assetURL)
            }
        } catch {
            if userInitiated { await inform("Couldn't check for updates", error.localizedDescription) }
        }
    }

    private func install(from assetURL: URL) async throws {
        let current = Bundle.main.bundleURL
        if current.path.contains("/AppTranslocation/") {
            await inform("Move Watched to Applications first",
                         "macOS is running Watched from a temporary location, so it can't update itself. " +
                         "Drag it into your Applications folder and open it from there.")
            return
        }

        let (downloaded, resp) = try await session.download(from: assetURL)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }

        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("WatchedUpdate-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let zip = work.appendingPathComponent("Watched.zip")
        try fm.moveItem(at: downloaded, to: zip)
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path])

        // Only swap in something that really is a Watched build.
        let newApp = work.appendingPathComponent("Watched.app")
        guard let newBundle = Bundle(url: newApp),
              newBundle.bundleIdentifier == Bundle.main.bundleIdentifier,
              fm.isExecutableFile(atPath: newApp.appendingPathComponent("Contents/MacOS/Watched").path) else {
            throw URLError(.cannotDecodeContentData)
        }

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

    private func inform(_ title: String, _ text: String) async {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        _ = await present(a)
    }
}
