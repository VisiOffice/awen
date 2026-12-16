# Awen for iOS (Swift 5.10 / SwiftUI, iOS 17+)

Native iOS client built directly against the Awen v1 API (`https://chat.visioffice.app` or any self-hosted `awen-server`).

## Architecture
- `Packages/AwenKit/`: pure Swift protocol, REST client (`AwenClient`), reconnecting RFC 6455 WebSocket actor (`AwenSocket`), and iOS Keychain session storage (`KeychainStore`).
- `AwenApp/`: SwiftUI `NavigationSplitView` app supporting:
  - VisiOffice OIDC sign-in via `ASWebAuthenticationSession` (`/auth/login?client=native` → `awen://auth/callback?code=...` → `POST /auth/native/exchange`), plus Bearer token mode for OSS self-hosters.
  - Organisation/workspace switching, `#channels`, Direct Messages, AI Agents, and People.
  - Realtime WebSockets, reactions, threads, PhotosPicker → Cloudflare R2 presigned uploads, unified search (messages + Sync transcripts), LiveKit Syncs, and blind-wake APNs device registration (`POST /v1/me/push-devices`).

## Build & Run (macOS + Xcode 16+)

```bash
# Run AwenKit unit tests:
swift test --package-path apps/ios/Packages/AwenKit

# Generate and open the Xcode project:
brew install xcodegen
cd apps/ios
xcodegen generate
open Awen.xcodeproj
```
