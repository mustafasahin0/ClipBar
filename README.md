<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="ClipBar App Icon" />
</p>

<h1 align="center">ClipBar</h1>

<p align="center">
  A free, open-source, ultra-lightweight native macOS menu bar clipboard manager (<code>⇧⌘C</code>).<br/>
  Pure Objective-C + C · 11.6 MB idle footprint · 0.0% idle CPU · 337 KB Universal Binary · Zero dependencies.
</p>

<p align="center">
  <a href="https://github.com/mustafasahin0/ClipBar/releases/latest/download/ClipBar-1.0.1-universal.dmg"><strong>Download DMG (Universal · Apple Silicon &amp; Intel)</strong></a>
  &nbsp;·&nbsp;
  <a href="https://mustafasahin0.github.io/ClipBar/"><strong>Live Website &amp; Interactive Demo</strong></a>
  &nbsp;·&nbsp;
  <a href="https://mustafasahin0.github.io/ClipBar/llms.txt"><strong>llms.txt</strong></a>
  &nbsp;·&nbsp;
  <a href="https://github.com/mustafasahin0/ClipBar/actions/workflows/ci.yml"><img src="https://github.com/mustafasahin0/ClipBar/actions/workflows/ci.yml/badge.svg" alt="CI" valign="middle" /></a>
</p>

<p align="center">
  <img src="docs/preview.png" width="820" alt="ClipBar macOS menu bar clipboard history popover and floating text and image preview sidecars" />
</p>

---

## Why ClipBar?

Clipboard managers like Maccy have an awesome `⇧⌘C` keyboard-first workflow and hover preview — but SwiftUI, SwiftData/SQLite, Sparkle XPC helpers, and Metal-backed views can consume 100–360+ MB of memory and spike CPU in the background.

**ClipBar** brings that same snappy `⇧⌘C` clipboard history, instant search, and floating hover/keyboard preview into a zero-bloat **Pure Objective-C + C** native macOS app — sitting right at the macOS memory and CPU floor:

| Metric (measured on macOS 27.3, ARM64) | ClipBar 1.0.0 | Maccy 2.8.0 |
| :--- | :---: | :---: |
| **Idle Physical Footprint (`vmmap`)** | **11.6 MB** (`0.1%` RAM) | 104.4 MB (+ 10.8 MB Sparkle XPC) |
| **Peak Physical Footprint** | **27.5 MB** (popover + preview sidecar) | 362.1 MB |
| **Idle CPU** | **0.0%** | Fluctuates 5% – 50% |
| **Universal Binary Size** | **337 KB** (`arm64` + `x86_64`) | ~20+ MB |
| **Third-Party Dependencies** | **0** (11 core Apple libraries) | SwiftUI, SwiftData, Sparkle, etc. |
| **Accessibility Permission Required** | **None** (optional for Auto-Paste) | Required for Auto-Paste |

### How It Stays Ultra-Light
- **Zero-Polling Global Shortcut (`⇧⌘C`)**: Uses Carbon `RegisterEventHotKey` directly — zero background key polling, zero Accessibility permission needed, `0.0%` CPU waiting for `⇧⌘C`.
- **Coalesced Pasteboard Monitor + `0 Hz` Sleep/Pause**: Checks `NSPasteboard.changeCount` (a single integer read) on a coalesced `dispatch_source_t` timer (`600 ms` + `150 ms` OS leeway), with instant checks on app switch, `⇧⌘C`, and menu bar click — and cancels the timer completely (`0 Hz`) when paused, sleeping, or screen-locked.
- **Zero-Idle-RAM Images & Large Clips**: Images are PNG-compressed with tiny Retina thumbnails on a background utility queue and saved to private `0600` files in `~/Library/Application Support/ClipBar/images/`, then immediately freed from RAM (`malloc_zone_pressure_relief`). Texts larger than 4 KB spill cleanly to `blobs/`.
- **Ephemeral Zero-Metal, Zero-TextKit Popover & Preview Sidecar**: Both the main popover and floating preview sidecar render directly into CPU `CGBitmapContext` → `CALayer.contents` (bypassing macOS's ~85 MB Metal `drawRect:` / `NSVisualEffectView` pipeline and TextKit/ICU overhead), keep the blinking search caret on a dedicated `CALayer` sublayer (`0%` open CPU), and deallocate completely on close.
- **No SQLite / CoreData / CFNetwork**: Persists history in a compact, atomic `0600` binary file (`history.bin`) and runs optional update checks out-of-process via `/usr/bin/curl`.

---

## Features

- **Instant Global Shortcut (`⇧⌘C`)**: Opens ClipBar right near your cursor (or Menu Bar / Screen Center) from any app or full-screen space.
- **Type-to-Search**: Start typing immediately to filter by multi-token keywords, CamelCase acronyms (e.g. `cb` → `ClipBar`), source app name (e.g. `safari`, `terminal`), or type (`image`, `files`, `url`, `color`, `pinned`).
- **Maccy-Style Hover & Keyboard Preview Sidecar (`⌘Y` / `⌥Space`)**: Dwelling for `1.5s` on any row (via mouse hover or `↑`/`↓` arrows; customizable via `defaults write com.local.ClipBar PreviewDelayMs <ms>`) opens an ephemeral side preview showing wrapped multi-line text (auto-monospaced for code/JSON/SQL, scrollable via trackpad/mouse wheel or `⌥↑`/`⌥↓`), large aspect-fit Retina images over a transparency checkerboard, scrollable full file paths, or vivid `#HEX`/`RGB`/`HSL` color cards — with zero idle RAM or CPU when closed. Configurable in Settings (`Auto (1.5s)` | `⌘Y Only` | `Off`).
- **Text, Images, File Paths, URLs & Hex Colors**: Automatically shows Retina image thumbnails, file icons, URL link icons, and live color swatches for copied hex codes (`#FF453A`, `#0A84FF`, `#0af`).
- **Copy by Default + Optional Auto-Paste (`⌘V`)**: Works out of the box with zero macOS permissions. Flip **Auto-Paste** on in the top bar or Settings (or press `⌥↵` for a one-off opposite action) whenever you want instant `⌘V` pasting.
- **Privacy First (Always On)**: Automatically ignores concealed/transient clipboard items (`org.nspasteboard.ConcealedType`, `TransientType`, `AutoGeneratedType`) and password managers (Apple Passwords, Keychain Access, 1Password, Bitwarden, KeePassXC, LastPass, Dashlane, Enpass, NordPass).
- **Quick Menu Bar Pause**: Right-click / `⌥`-click / `⌃`-click the menu bar icon to pause or resume monitoring (`0 Hz` when paused).
- **`clipbar://` URL Automation**: Trigger controls from Apple Shortcuts, Raycast, Alfred, or Terminal (`clipbar://open`, `clipbar://pause`, `clipbar://resume`, `clipbar://toggle-pause`, `clipbar://clear`, `clipbar://clear/all`, `clipbar://copy/1`, `clipbar://autopaste/on`, `clipbar://autopaste/off`).
- **Zero-Overhead Update Check**: Runs a single out-of-process `/usr/bin/curl` strict-HTTPS `HEAD` check (zero `CFNetwork`/`NSURLSession` in RAM) once after launch and on-demand from Settings (`v1.0.1 · Update`).

---

## Keyboard Shortcuts

| Shortcut | Action |
| :--- | :--- |
| **`⇧⌘C`** | Open / close ClipBar from anywhere |
| **Type anything** | Instant live search |
| **`↑` / `↓`** or **`⌃P` / `⌃N`** | Navigate clips |
| **`↵` (Return)** | Copy selected clip (or Auto-Paste if enabled) |
| **`⌥↵`** | Opposite action (one-off Auto-Paste or Copy-Only) |
| **`⌘1` – `⌘9`** | Instant copy/paste 1st–9th visible clip |
| **`⌘Y`** or **`⌥Space`** | Toggle floating preview sidecar immediately |
| **`⌥↑` / `⌥↓`** or **Scroll** | Scroll long text or file lists inside open preview sidecar |
| **`⌥P`** or **`⌘P`** | Pin / unpin selected clip |
| **`⌥⌫`** (or Forward Delete) | Delete selected clip (when search is empty) |
| **`⌘⌫`** | Clear search query |
| **`⌘,`** | Toggle inline Settings |
| **`Esc`** | Close Settings → Clear search → Close popover |
| **`⌘Q`** | Quit ClipBar |

---

## Installation

### Option 1: Homebrew (Recommended for easy updates)
```bash
brew install --cask mustafasahin0/tap/clipbar
```
Update anytime with:
```bash
brew upgrade --cask clipbar
```

### Option 2: Download Release DMG
1. Download [`ClipBar-1.0.1-universal.dmg`](https://github.com/mustafasahin0/ClipBar/releases/latest/download/ClipBar-1.0.1-universal.dmg) from [Releases](https://github.com/mustafasahin0/ClipBar/releases/latest).
2. Open the DMG and drag **ClipBar** into **Applications**.

> **First launch (unsigned open-source build):** Because this free project is ad-hoc signed rather than notarized with a paid Apple Developer account, macOS will ask you to approve it on first launch. Open **System Settings → Privacy & Security** and click **Open Anyway** (or right-click `ClipBar.app` → **Open**). If you are switching from Maccy, quit Maccy (or change its shortcut) so `⇧⌘C` routes directly to ClipBar.

### Option 3: Build from Source (macOS 13+, Xcode Command Line Tools)
```bash
git clone https://github.com/mustafasahin0/ClipBar.git
cd ClipBar
make install
open /Applications/ClipBar.app
```

Other Make targets:
- `make` — build native architecture `ClipBar.app`
- `make universal` — build Universal Binary (`arm64` + `x86_64`) `ClipBar.app`
- `make test` — run 105 pure-C unit tests (store, dedupe, pinning, search, binary persistence, preview geometry & scrolling, URL parser, update checker)
- `make icon` — regenerate `Resources/AppIcon.icns` & `docs/icon.png` from `scripts/make_icon.m`
- `make preview` — regenerate `docs/preview.png` from `scripts/make_preview.m`
- `make dmg` — build `dist/ClipBar-1.0.1-universal.dmg`
- `make clean` — remove build artifacts

---

## License

MIT — see [LICENSE](LICENSE).
