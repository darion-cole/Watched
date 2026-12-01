# Watched for Mac

A lightweight native macOS wrapper for watched.cx, built on WebKit.

- Fast and light: uses the system WebKit engine (no bundled Chromium), hardware video decode, persistent cache and login
- Routes through Cloudflare WARP: if WARP is in Proxy mode (`warp-cli mode proxy`, port 40000) the app uses it automatically; in normal WARP mode all traffic is already tunneled
- Ad & tracker blocker (View → Block Ads & Trackers), plus a loading bar
- Cast with Chrome (⌘⇧C): opens the current page in Chrome, since Chromecast only works through Chrome
- Automatic updates from this repo's GitHub releases (Watched → Check for Updates…)
- Instant tab switching: Home, Movies, Shows and Live TV each stay loaded in their own page, so clicking between them just shows the one that is already rendered (video in a hidden tab is paused)
- Resumes on the page you were last on
- Keyboard controls for any player: Space play/pause, ← / → skip 10 seconds, F full screen
- Ad blocklist updates itself from `blocklist.json` in this repo — add a domain there and every install picks it up within a few hours, no new build needed
- Shows a clear message with Try Again / Go Home instead of a blank window when a page can't load
- View → Reduce Visual Effects (on by default): swaps the site's frosted-glass nav blur for a solid bar to cut stutter on Home
- Blocks pop-ups and off-site redirects
- Window title shows the route in use ("via WARP proxy" or "direct")

## Install

Download `Watched-macOS.zip` from the latest release, unzip, and drag `Watched.app` to Applications.
The build is ad-hoc signed, so the first time, right-click the app → Open, or run:

    xattr -dr com.apple.quarantine /Applications/Watched.app

## Updates

Watched checks for a newer release at launch and every 6 hours, and offers to install it and relaunch.
Because this repo is private, it asks once for a fine-grained GitHub token with access only to
darion-cole/Watched and the permission Contents: Read-only. The token is stored at
`~/Library/Application Support/Watched/github-token`. Change it anytime from Watched → GitHub Token for Updates….

## Build locally

Requires macOS 14+ and Xcode Command Line Tools.

    bash build.sh

## Shortcuts

⌘⇧H Home · ⌘R Reload · ⌘[ Back · ⌘] Forward · ⌃⌘F Full screen · ⌘⇧C Cast with Chrome
