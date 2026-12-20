# Awen for iOS (Swift 5.10 / SwiftUI, iOS 17+)

Native iOS client built directly against the Awen v1 API (`https://chat.visioffice.app` or any self-hosted `awen-server`).

## Architecture
- `Packages/AwenKit/`: pure Swift protocol, REST client (`AwenClient`), reconnecting RFC 6455 WebSocket actor (`AwenSocket`), and iOS Keychain session storage (`KeychainStore`).
- `AwenApp/`: SwiftUI `NavigationSplitView` / iPhone tab bar app supporting:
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

## Automated TestFlight Pipeline

[`.github/workflows/ios-testflight.yml`](../../.github/workflows/ios-testflight.yml) automatically runs `AwenKit` tests, archives a Release iOS build, signs it using Apple Cloud-Managed Distribution signing (no `.p12` or `.mobileprovision` renewal needed), and uploads directly to TestFlight on:
- Every push to `main` touching `apps/ios/**`
- Release tags (`v*` or `ios-v*`)
- Manual triggers via **Actions → iOS TestFlight → Run workflow** (with optional `version`, `internal_only`, and `dry_run` inputs)

### One-time setup

1. Ensure the app record exists in **App Store Connect** with bundle ID `app.visioffice.awen`.
2. In **App Store Connect → Users and Access → Integrations → App Store Connect API**, create a Team Key with **App Manager** (or **Admin**) access and **Access to Cloud Managed Distribution Certificate** enabled, then download the `.p8` file.
3. Add these 4 secrets in **GitHub → Settings → Secrets and variables → Actions**:
   - `APPLE_TEAM_ID` — your 10-character Apple Developer Team ID
   - `ASC_KEY_ID` — Key ID of the App Store Connect API key
   - `ASC_ISSUER_ID` — Issuer ID (UUID) from App Store Connect
   - `ASC_PRIVATE_KEY_BASE64` — base64-encoded `.p8` key (`base64 -i AuthKey_XXXX.p8 | pbcopy`; raw `.p8` PEM text is also accepted)

`ITSAppUsesNonExemptEncryption` is set to `false` in `project.yml`, so uploaded builds clear export compliance automatically without manual clicks in App Store Connect.
