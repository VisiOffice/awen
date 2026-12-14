# Awen for Android (Kotlin / Jetpack Compose, API 29+)

Native Android client built directly against the Awen v1 API (`https://chat.visioffice.app` or any self-hosted `awen-server`).

## Architecture
- `data/Models.kt`, `data/AwenApi.kt`, `data/AwenSocket.kt`, `data/SecureSessionStore.kt`: `kotlinx.serialization` models, OkHttp REST + reconnecting WebSocket client, and `EncryptedSharedPreferences` (AES256-GCM) token storage.
- `ui/`: Jetpack Compose Material 3 dark-first UI supporting:
  - VisiOffice OIDC sign-in via Chrome Custom Tabs (`/auth/login?client=native` → `awen://auth/callback?code=...` → `POST /auth/native/exchange`), plus Bearer token mode for OSS self-hosters.
  - Organisation/workspace switcher, `#channels`, Direct Messages, AI Agents, People, threads, reactions, unified search, LiveKit Jams + live transcripts, R2 presigned uploads, and FCM blind-wake push registration (`POST /v1/me/push-devices`).

## Build & Run (Android Studio Ladybug+ / JDK 17)

Open `apps/android/` directly in Android Studio, or build from the terminal once Gradle wrapper is generated:

```bash
cd apps/android
gradle testDebugUnitTest assembleDebug
```
