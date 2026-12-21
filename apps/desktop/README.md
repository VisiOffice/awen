# Awen Desktop (Odin + Dagda v0.19)

GPU-rendered native Linux, macOS, and Windows desktop client built in Odin on [Dagda `v0.22.0`](https://github.com/dagda-framework/dagda/releases/tag/v0.22.0) and `packages/client/`.

## Features
- **Sign-in & Secrets:** System-browser OIDC SSO (`awen://auth/callback`) with single-instance handoff, masked token entry (`dagda.Masked_Field`), and OS credential store persistence (`app.visioffice.awen`).
- **Live Messaging:** Thread-safe `Client_State` driven by a pure-Odin RFC 6455 WebSocket client over `libcurl` + `sdlhost.request_rebuild`.
- **In-App Live Syncs (Audio / Video / Transcripts):**
  - Compact sidebar Sync dock bar and full Sync right panel with live participant tiles, speaking rings, RGBA video/screen-share stage, and real-time `jam.transcript` stream + manual note entry.
  - Global push-to-mute shortcut (`⌘⇧Space` / `Ctrl+Shift+Space`) and 1-click `Browser ↗` fallback.
  - Zero link-time WebRTC bloat: dynamically loads optional `libawen_livekit` (`packages/livekit-native`) via `core:dynlib` only when joining a Sync, or disable completely at compile time with `-define:AWEN_LIVEKIT=false`.
- **Chat UI on Dagda v0.19:**
  - Variable-height virtualized timeline (`dagda.Virtual_List_Spec`) with bottom pinning, `before_seq` stable prepend, and `sdlhost.measure_text` lazy heights
  - Colour emoji, HiDPI glyph atlas, selectable & copyable read-only message text
  - Clickable inline `https://` links, `@mentions`, `#channels`, `**bold**`, `~~strikethrough~~`, and `` `code` ``
  - Caret-anchored autocomplete popovers for `/slash`, `@mention`, and `#channel`
  - Starred channels, live online presence dots, Thread / Pins / Threads / Activity / Later / Search right panel
  - Slack-parity keymap & built-in Command Palette (`⌘K`) + Shortcut Sheet (`⌘/`)
  - System tray icon + close-to-tray, OS notifications + unread dock/taskbar badge, native macOS menu bar (`.Platform`)

## Build

Prerequisites on Linux: `sdl3`, `freetype2`, `libcurl`, plus a sans-serif font (e.g. `ttf-liberation`) for fallback glyphs.

The UI font is **Inter 4.1** on every platform. The static faces in `apps/desktop/fonts/` (SIL OFL 1.1, `fonts/OFL.txt`) are compiled into the binary and written on first launch to the user cache (`~/.cache/awen/fonts/inter-4.1`, `~/Library/Caches/Awen/...`, `%LOCALAPPDATA%\Awen\...`). Set `DAGDA_FONT` to override.

```bash
bash scripts/setup-odin.sh
bash scripts/setup-dagda.sh

# Development build (includes Dagda driver for inspection & automated UI tests):
./scripts/odin.sh build apps/desktop \
  -collection:awen=packages \
  -collection:dagda=.tools/dagda-v0.22.0 \
  -out:build/awen-desktop

# Release build (excludes the Dagda driver per Dagda #354):
./scripts/odin.sh build apps/desktop \
  -collection:awen=packages \
  -collection:dagda=.tools/dagda-v0.22.0 \
  -define:DAGDA_DRIVER=false \
  -o:speed \
  -out:build/awen-desktop-release

# Optional: build the native LiveKit WebRTC media bridge (loaded lazily at runtime):
bash scripts/build-livekit-native.sh

# Optional: compile out LiveKit media bridge probing entirely:
./scripts/odin.sh build apps/desktop \
  -collection:awen=packages \
  -collection:dagda=.tools/dagda-v0.22.0 \
  -define:AWEN_LIVEKIT=false \
  -out:build/awen-desktop-lite
```

## Run

```bash
# Connects using saved OS credential store token, or opens the Sign-In screen:
./build/awen-desktop

# Or pass a server URL and personal/device token directly:
./build/awen-desktop --server https://chat.visioffice.app --token awen_dev_...
```

## Headless Snapshot & Driver Verification

```bash
SDL_VIDEODRIVER=dummy ./build/awen-desktop \
  --no-single-instance --no-close-to-tray \
  --snap build/awen-desktop.png --tree build/awen-desktop.json
```
