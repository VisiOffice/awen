# Awen for Android (Kotlin / Jetpack Compose, API 29+)

Native Android client built directly against the Awen v1 API (`https://chat.visioffice.app` or any self-hosted `awen-server`).

## Architecture
- `data/Models.kt`, `data/AwenApi.kt`, `data/AwenSocket.kt`, `data/SecureSessionStore.kt`: `kotlinx.serialization` models, OkHttp REST + reconnecting WebSocket client, and `EncryptedSharedPreferences` (AES256-GCM) token storage.
- `data/BlindWakeHandler.kt`, `data/AwenPushReceiver.kt`: Zero-Google blind-wake push pipeline supporting UnifiedPush distributors (`ntfy`, `NextPush`, `Sunup`) and generic `app.visioffice.awen.ACTION_BLIND_WAKE` broadcasts. Push payloads never carry message plaintext — on wake, the app fetches the latest message over authenticated HTTPS and displays a local notification.
- `ui/`: Jetpack Compose Material 3 dark-first UI supporting:
  - VisiOffice OIDC sign-in via Chrome Custom Tabs (`/auth/login?client=native` → `awen://auth/callback?code=...` → `POST /auth/native/exchange`), plus Bearer token mode for OSS self-hosters.
  - Organisation/workspace switcher, `#channels`, Direct Messages, AI Agents, People, threads, reactions, unified search, LiveKit Syncs + live transcripts, R2 presigned uploads, and blind-wake push registration (`POST /v1/me/push-devices`).

## Push Notifications

### UnifiedPush (Zero-Google, Built-In)
`AwenPushReceiver` is registered in `AndroidManifest.xml` for UnifiedPush connector actions (`NEW_ENDPOINT`, `MESSAGE`, `UNREGISTERED`, `REGISTRATION_FAILED`) and `app.visioffice.awen.ACTION_BLIND_WAKE`. Self-hosted servers can route wake events via `AWEN_PUSH_WEBHOOK_URL` to any UnifiedPush distributor with zero Google Play Services dependency.

### Optional Firebase Cloud Messaging (FCM) Drop-In
To enable direct FCM HTTP v1 delivery for Play Store builds:
1. Add your Firebase project's `google-services.json` to `apps/android/app/google-services.json`.
2. Add the Google Services Gradle plugin (`com.google.gms.google-services`) and `com.google.firebase:firebase-messaging-ktx` dependency in `apps/android/app/build.gradle.kts`.
3. Add a `FirebaseMessagingService` subclass whose `onNewToken(token)` calls `BlindWakeHandler.registerEndpoint(applicationContext, token)` and whose `onMessageReceived(remoteMessage)` parses `BlindWakeHandler.parse(remoteMessage.data)` and calls `BlindWakeHandler.handleWake(applicationContext, wake)`.
4. Configure `AWEN_FCM_PROJECT_ID` and `AWEN_FCM_BEARER_TOKEN` on `awen-server`.

## Build & Run (Android Studio Ladybug+ / JDK 17)

Open `apps/android/` directly in Android Studio, or build from the terminal once Gradle is installed:

```bash
cd apps/android
gradle testDebugUnitTest assembleDebug
```

Every CI run also builds and uploads a ready-to-sideload debug APK artifact (`awen-android-debug-apk`).
