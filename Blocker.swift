// Ad/tracker blocker.
// - Launch is instant: the compiled rule list from last run is reused (WebKit caches it on disk).
// - The domain list updates itself from blocklist.json in the GitHub repo, then recompiles.

import Foundation
import WebKit

/// Used if the downloaded list isn't available yet.
let builtinBlockedDomains = [
    "doubleclick.net", "googlesyndication.com", "googleadservices.com", "googletagmanager.com",
    "googletagservices.com", "google-analytics.com", "adservice.google.com",
    "popads.net", "popcash.net", "propellerads.com", "propellerclick.com", "adsterra.com",
    "adsterratools.com", "highperformanceformat.com", "profitablecpmrate.com", "profitablegatecpm.com",
    "effectivegatecpm.com", "monetag.com", "onclickads.net", "onclickalgo.com", "clickadu.com",
    "hilltopads.net", "adcash.com", "exoclick.com", "exosrv.com", "juicyads.com", "trafficjunky.net",
    "a-ads.com", "ad-maven.com", "admaven.com", "galaksion.com", "richads.com", "rollerads.com",
    "pushame.com", "acint.net", "mgid.com", "taboola.com", "outbrain.com", "revcontent.com",
    "bidgear.com", "yllix.com", "adskeeper.com", "clksite.com", "dtscout.com",
    "histats.com", "mc.yandex.ru", "yandex.ru", "hotjar.com", "clarity.ms", "scorecardresearch.com",
    "quantserve.com", "facebook.net", "amplitude.com", "mixpanel.com", "segment.io",
]

struct Blocklist: Codable { var domains: [String] }

@MainActor
final class Blocker {
    static let shared = Blocker()

    private let identifier = "WatchedBlocker"
    private let hashKey = "blocklistHash"
    private(set) var list: WKContentRuleList?

    private var cacheURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Watched", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("blocklist.json")
    }

    private var cachedDomains: [String]? {
        guard let data = try? Data(contentsOf: cacheURL),
              let bl = try? JSONDecoder().decode(Blocklist.self, from: data), !bl.domains.isEmpty else { return nil }
        return bl.domains
    }

    private func clean(_ domains: [String]) -> [String] {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        let out = domains
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && $0.contains(".") && $0.unicodeScalars.allSatisfy(allowed.contains) }
        return Array(Set(out)).sorted()
    }

    /// Same URL-filter shape Safari content blockers use: matches the domain and any subdomain.
    private func rulesJSON(_ domains: [String]) -> String {
        let rules: [[String: Any]] = domains.map { d in
            let escaped = d.replacingOccurrences(of: ".", with: "\\.")
            return ["trigger": ["url-filter": "^[^:]+://+([^:/]+\\.)?\(escaped)[:/]"],
                    "action": ["type": "block"]]
        }
        let data = try! JSONSerialization.data(withJSONObject: rules)
        return String(data: data, encoding: .utf8)!
    }

    /// Stable FNV-1a hash (Swift's hashValue changes every launch).
    private func stableHash(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    /// Fast path at launch: reuse last run's compiled list; compile only when the list changed.
    func prepare() async {
        guard let store = WKContentRuleListStore.default() else { return }
        let json = rulesJSON(clean(cachedDomains ?? builtinBlockedDomains))
        let hash = stableHash(json)
        if UserDefaults.standard.string(forKey: hashKey) == hash,
           let existing = await lookUp(store) {
            list = existing
            return
        }
        do {
            list = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json)
            UserDefaults.standard.set(hash, forKey: hashKey)
        } catch {
            NSLog("Watched: blocklist failed to compile: \(error)")
        }
    }

    private func lookUp(_ store: WKContentRuleListStore) async -> WKContentRuleList? {
        await withCheckedContinuation { cont in
            store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in cont.resume(returning: list) }
        }
    }

    /// Pulls blocklist.json from the repo. Returns true if the list changed and was recompiled.
    func refresh(token: String?) async -> Bool {
        var req = URLRequest(url: URL(string: repoAPI + "/contents/blocklist.json")!)
        req.setValue("application/vnd.github.raw", forHTTPHeaderField: "Accept")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let t = token { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let remote = try? JSONDecoder().decode(Blocklist.self, from: data) else { return false }

        let domains = clean(remote.domains)
        guard !domains.isEmpty, domains != clean(cachedDomains ?? builtinBlockedDomains) else { return false }
        guard let out = try? JSONEncoder().encode(Blocklist(domains: domains)) else { return false }
        try? out.write(to: cacheURL, options: .atomic)
        await prepare()
        return true
    }
}
