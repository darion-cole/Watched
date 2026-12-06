# Watched for Mac

A fast, lightweight Mac app for [watched.cx](https://watched.cx). It's built on Safari's own engine (WebKit), so it uses far less memory than a browser tab in Chrome and plays video with hardware decoding.

Watched for Mac is an unofficial, independent project. It is not affiliated with, endorsed by, or connected to watched.cx. The app doesn't host, store, or provide any content; it only displays the watched.cx website.

If you enjoy it, you can support development on [Ko-fi](https://ko-fi.com/darioncole) ☕

## Features

- **Instant tab switching.** Home, Movies, Shows and Live TV each stay loaded, so switching between them is immediate. Video in a tab you leave is paused.
- **Picks up where you left off.** Reopens on the page you were last on.
- **Keyboard controls for any player.** Space to play or pause, ← / → to skip 10 seconds, F for full screen.
- **Built-in ad and tracker blocking**, with a block list that updates itself. You can turn it off in View → Block Ads & Trackers.
- **Pop-up and redirect blocking.** Ad pop-ups and redirects to other sites are stopped.
- **Automatic updates.** The app checks for new versions and installs them with one click (Watched → Check for Updates…).
- **Cast with Chrome** (⌘⇧C). Chromecast only works in Google Chrome, so this opens the current page there.
- **Cloudflare WARP support.** If WARP is running in proxy mode, the app uses it automatically.

## Install

Requires macOS 14 Sonoma or later on an Apple Silicon Mac (M1 or newer).

1. Download `Watched-macOS.zip` from the [latest release](https://github.com/darion-cole/Watched/releases/latest).
2. Unzip it and drag **Watched** into your **Applications** folder.
3. Open it. Because the app isn't notarized by Apple, macOS will block it the first time:
   - Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to the message about Watched. Or:
   - Run this once in Terminal:

         xattr -dr com.apple.quarantine /Applications/Watched.app

After that, updates install themselves.

## Shortcuts

| Shortcut | Action |
| --- | --- |
| Space | Play / pause |
| ← / → | Skip back / forward 10 seconds |
| F | Full screen video |
| ⌘⇧H | Home |
| ⌘R | Reload |
| ⌘[ / ⌘] | Back / forward |
| ⌘⇧C | Cast with Chrome |
| ⌃⌘F | Full screen window |

## Troubleshooting

- **The page won't load.** Check your internet connection. If watched.cx is blocked on your network, a VPN such as Cloudflare WARP (1.1.1.1) can help.
- **A video player won't start.** Try turning off View → Block Ads & Trackers.
- **The site looks slightly different from the browser.** View → Reduce Visual Effects swaps the site's blurred menu bar for a solid one to keep scrolling smooth. Turn it off to get the original look.

## Building from source

Requires macOS 14+ and the Xcode Command Line Tools (`xcode-select --install`).

    bash build.sh

New releases are built automatically by GitHub Actions on every push to `main`. The ad block list lives in [`blocklist.json`](blocklist.json); installed apps pick up changes to it within a few hours, with no new build needed.
