# Contributing to ClipBar

Thanks for your interest in contributing to **ClipBar**!

## Design Philosophy

ClipBar is a Pure Objective-C + C macOS menu bar clipboard manager (`⇧⌘C`) engineered to sit right at the native macOS memory and CPU floor:

- **Zero bloat**: No Swift, SwiftUI, Electron, CoreData/SwiftData/SQLite, `CFNetwork`/`NSURLSession`, TextKit (`NSTextField`/`NSTextView`), `NSMenu`, `NSVisualEffectView`, Sparkle XPC helpers, or third-party dependencies.
- **Strict guardrails**: Universal binary (`arm64` + `x86_64`) ≤ 350 KB, strictly 11 allowed macOS system libraries (`otool -L`), `~11.6 MB` idle physical footprint, and `0.0%` idle CPU.

Before writing code, please read [AGENTS.md](AGENTS.md) for the complete architecture invariants and CI checks.

---

## Before Opening a Pull Request

- For bug fixes and small refinements, feel free to open a PR directly.
- For new features or UI changes, please open an issue first to make sure they fit ClipBar's ultra-minimal scope.
- If a change affects user-facing behavior, shortcuts, or controls, keep `README.md`, `docs/llms.txt`, and the interactive web demo in `docs/index.html` in sync.

---

## Local Development & Verification

Prerequisites: macOS 13+ with Xcode Command Line Tools (`clang`).

Run the exact CI checks locally before submitting a PR:

```bash
# Run pure-C unit tests (store, dedupe, pin, search, binary persistence, preview geometry, URLs, update check)
make test

# Strict universal build (-Werror + LTO)
make universal

# Verify signature, <= 350 KB size, and 11-library otool -L guardrail
codesign --verify --deep --strict ClipBar.app
stat -f%z ClipBar.app/Contents/MacOS/ClipBar
otool -L ClipBar.app/Contents/MacOS/ClipBar
```

---

## Reporting Bugs & Security Issues

- **Bugs**: Open a GitHub Issue with your macOS version, architecture (Apple Silicon / Intel), ClipBar version, source/target app, and clear reproduction steps.
- **Security vulnerabilities**: Please report privately via [SECURITY.md](SECURITY.md) instead of opening a public issue.
