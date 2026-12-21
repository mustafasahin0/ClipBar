## Summary

<!-- Briefly describe what this PR changes and why. -->

## Testing

<!-- Describe the tests and manual verification you ran. -->

## Checklist

- [ ] Preserves Pure Objective-C + C zero-bloat architecture (no Swift, SwiftUI, CoreData/SwiftData/SQLite, `CFNetwork`/`NSURLSession`, TextKit, `NSMenu`, `NSVisualEffectView`, Sparkle, or third-party dependencies)
- [ ] `make test` passes
- [ ] Strict `make universal` build passes (`-Werror`, `≤ 350 KB`, 11 allowed `otool -L` libraries)
- [ ] Documentation (`README.md`, `docs/index.html`, `docs/llms.txt`, `CHANGELOG.md`) updated if user-facing behavior changed
